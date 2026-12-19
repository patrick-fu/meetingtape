"""Run with python3 -m unittest discover -s Tests/MeetingTapeTranscriptionTests -p 'test_*.py'."""
import importlib.util
from pathlib import Path
from types import ModuleType, SimpleNamespace
import sys
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    'local_runner', Path(__file__).resolve().parents[2] / 'Resources/Transcription/local_runner.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


class LocalRunnerTests(unittest.TestCase):
    def transcribe(self, generate):
        stt = ModuleType('mlx_audio.stt')
        stt.load = lambda _: SimpleNamespace(generate=generate)
        with patch.dict(sys.modules, {'mlx_audio': ModuleType('mlx_audio'), 'mlx_audio.stt': stt}):
            return runner.transcribe('qwen', Path('/fixture'), [], 30.0)

    def test_token_exhaustion_is_not_a_successful_transcript(self):
        def endless(_samples, **options):
            count = options.get('max_tokens', 8192)
            return SimpleNamespace(text='这个。' * count, segments=[], generation_tokens=count)
        result = self.transcribe(endless)
        self.assertTrue('error' in result, 'exhausted generation must fail')
        self.assertEqual(result.get('errorCode'), 'decoder_exhausted')
        self.assertNotIn('text', result)
        self.assertIn('这个。', result['raw']['text'])

    def test_one_second_exhaustion_is_also_rejected(self):
        stt = ModuleType('mlx_audio.stt')
        def endless(_samples, **options):
            count = options.get('max_tokens', 8192)
            return SimpleNamespace(text='嗯' * count, segments=[], generation_tokens=count)
        stt.load = lambda _: SimpleNamespace(generate=endless)
        with patch.dict(sys.modules, {'mlx_audio': ModuleType('mlx_audio'), 'mlx_audio.stt': stt}):
            result = runner.transcribe('qwen', Path('/fixture'), [], 1.0)
        self.assertTrue('error' in result)
        self.assertLessEqual(result['raw']['generation_tokens'], 256)

    def test_ordinary_fillers_and_repetitions_are_preserved(self):
        text = '嗯，嗯，这个这个方案需要再讨论。'
        result = self.transcribe(lambda *_args, **_kwargs: SimpleNamespace(
            text=text, segments=[{'start': 0, 'end': 30, 'text': text}], generation_tokens=24))
        self.assertEqual(result['text'], text)
        self.assertEqual(result['segments'][0]['text'], text)
        self.assertNotIn('error', result)

    def test_quality_failure_is_written_and_exits_nonzero(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root/'model').mkdir()
            (root/'model/config.json').write_text('{}')
            output = root/'output.json'
            args = ['local_runner', '--model-type', 'qwen', '--model', str(root/'model'),
                    '--audio', str(root/'input.wav'), '--output', str(output)]
            failure = {'error': '生成达到上限', 'raw': {'text': '嗯' * 100}}
            with patch.object(sys, 'argv', args), patch.object(runner, 'read_pcm', return_value=([], 30)), \
                 patch.object(runner, 'transcribe', return_value=failure):
                self.assertNotEqual(runner.main(), 0)
            import json
            self.assertEqual(json.loads(output.read_text())['raw'], failure['raw'])


class MossRunnerTests(unittest.TestCase):
    def transcribe(self, generate, parsed, duration=30.0, parse=None, samples=None):
        inference = ModuleType('moss_transcribe_diarize.inference_utils')
        inference.DEFAULT_PROMPT = 'transcribe'
        model = ModuleType('moss_transcribe_diarize.mlx.model')
        model.load_model = lambda *_args, **_kwargs: SimpleNamespace(generate=generate)
        parser = ModuleType('moss_transcribe_diarize.transcript_parser')
        parser.parse_transcript = parse or (lambda _: parsed)
        with patch.dict(sys.modules, {
            'moss_transcribe_diarize': ModuleType('moss_transcribe_diarize'),
            'moss_transcribe_diarize.mlx': ModuleType('moss_transcribe_diarize.mlx'),
            inference.__name__: inference, model.__name__: model, parser.__name__: parser,
        }):
            return runner.transcribe('moss', Path('/fixture'), [] if samples is None else samples, duration)

    def test_exhaustion_preserves_raw_without_publishing_text(self):
        def endless(_samples, **options):
            return SimpleNamespace(text='[0.00][S01] It was a small fish.[1.00]' * 300,
                                   generation_tokens=options['max_tokens'])
        result = self.transcribe(endless, [])
        self.assertTrue('error' in result, 'MOSS exhaustion must fail')
        self.assertEqual(result.get('errorCode'), 'decoder_exhausted')
        self.assertNotIn('text', result)
        self.assertIn('small fish', result['raw']['text'])
        self.assertLess(result['raw']['generation_tokens'], 8192)

    def test_short_chunk_exhaustion_has_a_bounded_budget(self):
        result = self.transcribe(lambda _samples, **options: SimpleNamespace(
            text='loop', generation_tokens=options['max_tokens']), [], duration=1.0)
        self.assertTrue('error' in result)
        self.assertLessEqual(result['raw']['generation_tokens'], 512)

    def test_valid_speaker_segments_and_empty_silence_are_kept(self):
        segment = SimpleNamespace(start=0, end=2, text='嗯，这个这个方案。', speaker='S01')
        result = self.transcribe(lambda *_args, **_kwargs: SimpleNamespace(
            text='[0.00][S01]嗯，这个这个方案。[2.00]', generation_tokens=30), [segment])
        self.assertEqual(result['text'], segment.text)
        self.assertEqual(result['segments'][0]['speaker'], 'S01')
        self.assertEqual(result['timestampPrecision'], 'segment')
        empty = self.transcribe(lambda *_args, **_kwargs: SimpleNamespace(
            text='', generation_tokens=0), [])
        self.assertEqual(empty['text'], '')
        self.assertNotIn('error', empty)

    def test_unparsed_moss_structural_tags_are_stripped(self):
        for raw in (
            '[0.00][S01][0.03]',
            '[2.12][S01][2.62][3.12][S01][3.62][101.',
            '[2.12][S01][2.62][101. \n',
            '[0.00][S01][101.[0.05]',
            '[0.12][S01][0.34][S02',
            '[0.00][S01][0.22][',
        ):
            result = self.transcribe(lambda *_args, _r=raw, **_kwargs: SimpleNamespace(
                text=_r, generation_tokens=40), [])
            self.assertEqual(result['text'], '')
            self.assertEqual(result['segments'], [])
            self.assertNotIn('error', result)

        unclosed = self.transcribe(lambda *_args, **_kwargs: SimpleNamespace(
            text='[27.82][S01] Um, okay, uh, you mentioned.', generation_tokens=20), [])
        self.assertEqual(unclosed['text'], 'Um, okay, uh, you mentioned.')

        multiline = self.transcribe(lambda *_args, **_kwargs: SimpleNamespace(
            text='[0.00][S01]Hello[1.00]\n[1.00][S02]World[2.00]', generation_tokens=20), [])
        self.assertEqual(multiline['text'], 'Hello\nWorld')

        for raw in (
            '[0][S01][1]',
            '[0][S01][1][2][S02][3]',
        ):
            result = self.transcribe(lambda *_args, _r=raw, **_kwargs: SimpleNamespace(
                text=_r, generation_tokens=20), [])
            self.assertEqual(result['text'], '')
            self.assertEqual(result['segments'], [])
            self.assertNotIn('error', result)

        for plain_text in (
            'We checked [100] items.',
            'We use [S01] and [3.14] today.',
            '[S3] bucket',
        ):
            plain = self.transcribe(lambda *_args, _t=plain_text, **_kwargs: SimpleNamespace(
                text=_t, generation_tokens=10), [])
            self.assertEqual(plain['text'], plain_text)

        unclosed_with_brackets = self.transcribe(lambda *_args, **_kwargs: SimpleNamespace(
            text='[0.00][S01]请核对依赖版本 [1.23] 后再发布', generation_tokens=20), [])
        self.assertEqual(unclosed_with_brackets['text'], '请核对依赖版本 [1.23] 后再发布')

        unclosed_with_speaker_literal = self.transcribe(lambda *_args, **_kwargs: SimpleNamespace(
            text='[0.00][S01] Check [S3] bucket and [3.14] today.', generation_tokens=20), [])
        self.assertEqual(unclosed_with_speaker_literal['text'], 'Check [S3] bucket and [3.14] today.')

    def check_moss_text_boundaries(self, parse=None):
        first = SimpleNamespace(start=0, end=1, speaker='S01', text='第一句')
        late = SimpleNamespace(start=30.05, end=30.08, speaker='S01', text='丙')
        closed = '[0.00][S01]第一句[1.00]'
        for raw, parsed, expected, precision in (
            ('[0.00][S01', [], '', 'chunk'),
            ('[0.00][S0', [], '', 'chunk'),
            ('[0.00][1.00]', [], '', 'chunk'),
            ('[100]', [], '[100]', 'chunk'),
            ('We checked [100] items.', [], 'We checked [100] items.', 'chunk'),
            ('We use [S01] and [3.14] today.', [], 'We use [S01] and [3.14] today.', 'chunk'),
            ('[S3] bucket', [], '[S3] bucket', 'chunk'),
            ('[0.00][S01][100] 个任务', [], '[100] 个任务', 'chunk'),
            ('[0.00][S01]编号\n[100]\n继续', [], '编号\n[100]\n继续', 'chunk'),
            ('[0.00]\n[S01]你好', [], '你好', 'chunk'),
            ('[0.00][S01]请核对依赖版本 [1.23] 后再发布', [], '请核对依赖版本 [1.23] 后再发布', 'chunk'),
            ('[0.00][S01] Check [S3] bucket and [3.14] today.', [], 'Check [S3] bucket and [3.14] today.', 'chunk'),
            (closed + '[30.05][S01]丙[30.08]', [first, late], '第一句\n丙', 'chunk'),
            (closed + '[1.00][S02]末尾决定延期', [first], '第一句\n末尾决定延期', 'chunk'),
            (closed + '[101.', [first], '第一句', 'segment'),
            (closed + '[1.50][S0', [first], '第一句', 'segment'),
        ):
            with self.subTest(raw=raw):
                result = self.transcribe(lambda *_args, **_kwargs: SimpleNamespace(
                    text=raw, generation_tokens=20), parsed, parse=parse)
                self.assertEqual(result['text'], expected)
                self.assertEqual(result['timestampPrecision'], precision)
                self.assertEqual([seg['text'] for seg in result['segments']],
                                 [first.text] if precision == 'segment' else [])

    def test_moss_text_boundaries(self):
        self.check_moss_text_boundaries()

    def test_installed_moss_parser_text_boundaries(self):
        try:
            from moss_transcribe_diarize.transcript_parser import parse_transcript
        except ModuleNotFoundError as error:
            if error.name != 'moss_transcribe_diarize':
                raise
            self.skipTest('MOSS runtime is not installed')
        self.check_moss_text_boundaries(parse_transcript)

    def test_parsed_tag_only_segments_are_discarded_while_real_speech_is_kept(self):
        # Mirrors real moss_transcribe_diarize.transcript_parser outputs on malformed tag sequences:
        # e.g. '[0.00][S01][S02][1.00]' -> segment text '[S02]'
        # and '[2.12][S01][2.62][3.12][S01][1.50][3.62][101.' -> segment text '[1.50]'
        for raw, fake_parsed in (
            ('[0.00][S01][S02][1.00]',
             [SimpleNamespace(start=0.0, end=1.0, speaker='S01', text='[S02]')]),
            ('[2.12][S01][2.62][3.12][S01][1.50][3.62][101.',
             [SimpleNamespace(start=3.12, end=3.62, speaker='S01', text='[1.50]')]),
        ):
            result = self.transcribe(lambda *_args, _r=raw, **_kwargs: SimpleNamespace(
                text=_r, generation_tokens=30), fake_parsed)
            self.assertEqual(result['text'], '')
            self.assertEqual(result['segments'], [])
            self.assertNotIn('error', result)

        mixed = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(
                text='[0.00][S01][S02][1.00][1.00][S02]真正的话[2.00]', generation_tokens=30),
            [
                SimpleNamespace(start=0.0, end=1.0, speaker='S01', text='[S02]'),
                SimpleNamespace(start=1.0, end=2.0, speaker='S02', text='真正的话'),
            ],
        )
        self.assertEqual(mixed['text'], '真正的话')
        self.assertEqual([seg['text'] for seg in mixed['segments']], ['真正的话'])
        self.assertEqual(mixed['timestampPrecision'], 'segment')

    def test_moss_drops_digital_silence_hallucinations_and_keeps_voiced_speech(self):
        # 30s at 16 kHz: voiced burst only at 7.4s..8.0s, AAC silence floor (<= 4 LSB) elsewhere.
        samples = [0.0] * (30 * 16000)
        for i in range(int(7.4 * 16000), int(8.0 * 16000)):
            samples[i] = 0.25 if (i % 2 == 0) else -0.25
        # Single 4-LSB AAC quantization floor sample inside silent tail must still count as silence.
        samples[int(16.2 * 16000)] = 4.0 / 32768.0

        parsed = [SimpleNamespace(start=7.47, end=7.97, speaker='S01', text='Hi.')]
        raw_parts = ['[7.47][S01] Hi.[7.97]']
        for sec in range(10, 30):
            parsed.append(SimpleNamespace(start=float(sec), end=float(sec) + 0.5, speaker='S01', text="I'm here."))
            raw_parts.append(f'[{sec:.2f}][S01] I\'m here.[{sec + 0.5:.2f}]')

        result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=''.join(raw_parts), generation_tokens=417),
            parsed,
            samples=samples,
        )
        self.assertNotIn('error', result)
        self.assertEqual(result['text'], 'Hi.')
        self.assertEqual([seg['text'] for seg in result['segments']], ['Hi.'])
        self.assertEqual(result['timestampPrecision'], 'segment')

    def test_moss_keeps_single_voiced_utterance_when_silence_tail_echoes_it(self):
        samples = [0.0] * (30 * 16000)
        for i in range(int(5.0 * 16000), int(5.5 * 16000)):
            samples[i] = 0.2
        parsed = [SimpleNamespace(start=5.0, end=5.5, speaker='S01', text='Okay.')]
        raw_parts = ['[5.00][S01] Okay.[5.50]']
        for sec in range(10, 18):
            parsed.append(SimpleNamespace(start=float(sec), end=float(sec) + 0.5, speaker='S01', text='Okay.'))
            raw_parts.append(f'[{sec:.2f}][S01] Okay.[{sec + 0.5:.2f}]')

        result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=''.join(raw_parts), generation_tokens=200),
            parsed,
            samples=samples,
        )
        self.assertNotIn('error', result)
        self.assertEqual([seg['text'] for seg in result['segments']], ['Okay.'])

    def test_moss_rejects_voiced_runaway_loop_spilling_into_silence(self):
        samples = [0.0] * (30 * 16000)
        for i in range(int(5.0 * 16000), int(7.0 * 16000)):
            samples[i] = 0.15
        parsed = [SimpleNamespace(start=5.0, end=5.5, speaker='S01', text='Hi.')]
        raw_parts = ['[5.00][S01] Hi.[5.50]']
        for idx in range(12):
            start = 5.5 + idx * 0.5
            parsed.append(SimpleNamespace(start=start, end=start + 0.5, speaker='S01', text="I'm here."))
            raw_parts.append(f'[{start:.2f}][S01] I\'m here.[{start + 0.5:.2f}]')

        result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=''.join(raw_parts), generation_tokens=300),
            parsed,
            samples=samples,
        )
        self.assertEqual(result.get('errorCode'), 'decoder_repetition')
        self.assertNotIn('text', result)

    def test_moss_rejects_sub_budget_repetition_loops_and_preserves_natural_speech(self):
        # 1. Consecutive identical segments (>= 8) below max_tokens
        parsed_loop = [
            SimpleNamespace(start=float(i), end=float(i) + 0.5, speaker='S01', text="I'm sorry.")
            for i in range(8)
        ]
        raw_loop = ''.join(f'[{i:.2f}][S01] I\'m sorry.[{i + 0.5:.2f}]' for i in range(8))
        loop_result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=raw_loop, generation_tokens=150),
            parsed_loop,
        )
        self.assertEqual(loop_result.get('errorCode'), 'decoder_repetition')

        # 2. Alternating 2-segment cycle (>= 4 cycles)
        parsed_cycle = []
        raw_cycle = []
        for i in range(10):
            phrase = '嗯。' if i % 2 == 0 else '好。'
            parsed_cycle.append(SimpleNamespace(start=float(i), end=float(i) + 0.5, speaker='S01', text=phrase))
            raw_cycle.append(f'[{i:.2f}][S01] {phrase}[{i + 0.5:.2f}]')
        cycle_result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=''.join(raw_cycle), generation_tokens=160),
            parsed_cycle,
        )
        self.assertEqual(cycle_result.get('errorCode'), 'decoder_repetition')

        # 3. Unclosed chunk text with repeated lines (e.g., "It was a small fish." x 10)
        unclosed_loop = '\n'.join(['It was a small fish.'] * 10)
        chunk_result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=unclosed_loop, generation_tokens=120),
            [],
        )
        self.assertEqual(chunk_result.get('errorCode'), 'decoder_repetition')

        # 4. Natural human backchanneling (comma-separated "Okay, okay..." and <=4 consecutive "嗯。") stays intact
        natural_segments = [
            SimpleNamespace(start=0.0, end=3.0, speaker='S01', text='Just for our interviewers, speak openly.'),
            SimpleNamespace(start=3.0, end=5.0, speaker='S02', text='Okay, okay, okay, okay.'),
            SimpleNamespace(start=5.0, end=7.0, speaker='S02', text='Okay, okay, okay.'),
            SimpleNamespace(start=7.0, end=9.0, speaker='S02', text='Okay, no matter.'),
        ]
        natural_raw = ''.join(f'[{s.start:.2f}][{s.speaker}] {s.text}[{s.end:.2f}]' for s in natural_segments)
        natural_result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=natural_raw, generation_tokens=101),
            natural_segments,
        )
        self.assertNotIn('error', natural_result)
        self.assertEqual(len(natural_result['segments']), 4)

    def test_repetition_guard_preserves_normal_repeated_segments_and_numbers(self):
        repeated_phrase = [
            SimpleNamespace(start=float(i * 2), end=float(i * 2) + 0.5, speaker='S01', text='I agree.')
            for i in range(6)
        ]
        repeated_raw = ''.join(f'[{s.start:.2f}][S01] {s.text}[{s.end:.2f}]' for s in repeated_phrase)
        phrase_result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=repeated_raw, generation_tokens=120),
            repeated_phrase,
        )
        self.assertNotIn('error', phrase_result)
        self.assertEqual(len(phrase_result['segments']), 6)

        repeated_numbers = [
            SimpleNamespace(start=float(i * 2), end=float(i * 2) + 0.5, speaker='S01', text='0.5')
            for i in range(6)
        ]
        numbers_raw = ''.join(f'[{s.start:.2f}][S01] {s.text}[{s.end:.2f}]' for s in repeated_numbers)
        numbers_result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=numbers_raw, generation_tokens=120),
            repeated_numbers,
        )
        self.assertNotIn('error', numbers_result)
        self.assertEqual(len(numbers_result['segments']), 6)

    def test_moss_drops_boundary_segment_at_start_of_silent_repetition_run(self):
        samples = [0.0] * (30 * 16000)
        for i in range(int(7.4 * 16000), int(8.0 * 16000)):
            samples[i] = 0.25 if i % 2 == 0 else -0.25
        parsed = [SimpleNamespace(start=7.44, end=7.94, speaker='S01', text='Hi.')]
        raw_parts = ['[7.44][S01] Hi.[7.94]']
        for i in range(8):
            start = 7.94 if i == 0 else 10.0 + (i - 1)
            end = 10.0 if i == 0 else start + 1.0
            parsed.append(SimpleNamespace(start=start, end=end, speaker='S01', text='This is a test.'))
            raw_parts.append(f'[{start:.2f}][S01] This is a test.[{end:.2f}]')
        result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=''.join(raw_parts), generation_tokens=300),
            parsed,
            samples=samples,
        )
        self.assertNotIn('error', result)
        self.assertEqual([seg['text'] for seg in result['segments']], ['Hi.'])

    def test_qwen_sub_budget_repetition_loop_is_rejected(self):
        stt = ModuleType('mlx_audio.stt')
        repeated = '这个方案。' * 10
        stt.load = lambda _: SimpleNamespace(
            generate=lambda *_args, **_kwargs: SimpleNamespace(text=repeated, segments=[], generation_tokens=90)
        )
        with patch.dict(sys.modules, {'mlx_audio': ModuleType('mlx_audio'), 'mlx_audio.stt': stt}):
            result = runner.transcribe('qwen', Path('/fixture'), [], 30.0)
        self.assertEqual(result.get('errorCode'), 'decoder_repetition')
        self.assertNotIn('text', result)

    def test_all_silent_segments_publish_empty_and_unclosed_silent_tail_is_stripped(self):
        samples = [0.0] * (30 * 16000)
        # 1. All segments silent -> empty text, empty segments, no error
        all_silent = [
            SimpleNamespace(start=float(sec), end=float(sec) + 0.5, speaker='S01', text="I'm here.")
            for sec in range(2, 12)
        ]
        all_silent_raw = ''.join(f'[{s.start:.2f}][S01] I\'m here.[{s.end:.2f}]' for s in all_silent)
        empty = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=all_silent_raw, generation_tokens=200),
            all_silent,
            samples=samples,
        )
        self.assertNotIn('error', empty)
        self.assertEqual(empty['text'], '')
        self.assertEqual(empty['segments'], [])

        # 2. Voiced speech [0..4s] + silent "I'm here." x 8 + unclosed silent tail [29.50][S01] I'm here.
        for i in range(0, 4 * 16000):
            samples[i] = 0.2
        voiced_plus_tail = [SimpleNamespace(start=0.5, end=3.5, speaker='S01', text='Hello team.')]
        parts = ['[0.50][S01] Hello team.[3.50]']
        for sec in range(10, 18):
            voiced_plus_tail.append(SimpleNamespace(start=float(sec), end=float(sec) + 0.5, speaker='S01', text="I'm here."))
            parts.append(f'[{sec:.2f}][S01] I\'m here.[{sec + 0.5:.2f}]')
        parts.append('[29.50][S01] I\'m here.')
        result = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=''.join(parts), generation_tokens=220),
            voiced_plus_tail,
            samples=samples,
        )
        self.assertNotIn('error', result)
        self.assertEqual([seg['text'] for seg in result['segments']], ['Hello team.'])
        self.assertEqual(result['timestampPrecision'], 'segment')

    def test_spaced_backchannels_decimals_and_adjacent_silence_boundaries(self):
        # 1. Six spaced backchannels across 30s in a single-speaker track must NOT be rejected.
        spaced = [
            SimpleNamespace(start=float(i * 4 + 1), end=float(i * 4 + 1.4), speaker='S01', text='嗯。')
            for i in range(6)
        ] + [SimpleNamespace(start=26.0, end=29.0, speaker='S01', text='那你后来怎么解决的？')]
        spaced_raw = ''.join(f'[{s.start:.2f}][S01] {s.text}[{s.end:.2f}]' for s in spaced)
        ok_spaced = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=spaced_raw, generation_tokens=80),
            spaced,
        )
        self.assertNotIn('error', ok_spaced)
        self.assertEqual(len(ok_spaced['segments']), 7)

        # 2. Repeated decimal numbers must NOT be mis-split by sentence regex.
        decimals = ', '.join(['0.5'] * 14) + '.'
        ok_dec = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=decimals, generation_tokens=60),
            [],
        )
        self.assertNotIn('error', ok_dec)

        # 3. Silent hallucination starting 0.05s after voiced speech must NOT inherit voiced energy via padding,
        #    and two isolated transient clicks inside a silent loop must NOT kill the preceding real speech.
        samples = [0.0] * (30 * 16000)
        for i in range(int(1.0 * 16000), int(8.0 * 16000)):
            samples[i] = 0.25
        # Two isolated 1ms clicks (>32 LSB peak, <3 LSB RMS over 0.5s) at 14.2s and 22.2s
        for click_sec in (14.2, 22.2):
            for i in range(int(click_sec * 16000), int(click_sec * 16000) + 16):
                samples[i] = 120.0 / 32768.0
        parsed = [SimpleNamespace(start=1.0, end=8.0, speaker='S01', text="That's the plan.")]
        raw_parts = ['[1.00][S01] That\'s the plan.[8.00]']
        starts = [8.05] + [float(sec) for sec in range(10, 26)]
        for st in starts:
            parsed.append(SimpleNamespace(start=st, end=st + 0.5, speaker='S01', text="I'm here."))
            raw_parts.append(f'[{st:.2f}][S01] I\'m here.[{st + 0.5:.2f}]')
        kept = self.transcribe(
            lambda *_args, **_kwargs: SimpleNamespace(text=''.join(raw_parts), generation_tokens=360),
            parsed,
            samples=samples,
        )
        self.assertNotIn('error', kept)
        self.assertEqual([seg['text'] for seg in kept['segments']], ["That's the plan."])

    def test_comma_unpunctuated_period2_and_symbol_loops_are_rejected(self):
        # Comma-separated non-filler phrase loop
        comma_loop = '，'.join(['这个方案'] * 9)
        self.assertTrue(runner.has_repetition_loop([], comma_loop))

        # Unpunctuated repeated loop
        unpunct = 'hello world ' * 12
        self.assertTrue(runner.has_repetition_loop([], unpunct))

        # Sentence-level 5-cycle period-2 loop (10 sentences < 12)
        sent_cycle = 'Hi there. Bye now. ' * 5
        self.assertTrue(runner.has_repetition_loop([], sent_cycle))

        # Pure punctuation/symbol-only segment loop
        sym_segs = [{'start': float(i), 'end': float(i) + 0.5, 'text': '...'} for i in range(10)]
        self.assertTrue(runner.has_repetition_loop(sym_segs, '\n'.join(['...'] * 10)))

    def test_is_silent_audio_span_edge_cases_and_numpy_parity(self):
        samples = [0.0] * (2 * 16000)
        # Non-finite and out-of-range inputs fail safe (not silent, no exception)
        self.assertFalse(runner.is_silent_audio_span(samples, float('nan'), 1.0))
        self.assertFalse(runner.is_silent_audio_span(samples, 1.0, float('inf')))
        self.assertFalse(runner.is_silent_audio_span(samples, 5.0, 6.0))
        self.assertFalse(runner.is_silent_audio_span(samples, 1.0, 0.5))
        nan_samples = [0.0] * 1600 + [float('nan')] + [0.0] * 1600
        self.assertFalse(runner.is_silent_audio_span(nan_samples, 0.0, 0.2))

        # Exact silence vs quiet-speech boundary
        quiet_speech = [100.0 / 32768.0] * (16000)
        self.assertFalse(runner.is_silent_audio_span(quiet_speech, 0.0, 1.0))
        aac_floor = [0.0] * 16000
        aac_floor[500] = 20.0 / 32768.0
        self.assertTrue(runner.is_silent_audio_span(aac_floor, 0.0, 1.0))

        try:
            import numpy as np
        except ModuleNotFoundError:
            return
        self.assertTrue(runner.is_silent_audio_span(np.array(aac_floor, dtype=np.float32), 0.0, 1.0))
        self.assertFalse(runner.is_silent_audio_span(np.array(quiet_speech, dtype=np.float32), 0.0, 1.0))
        self.assertFalse(runner.is_silent_audio_span(np.array(nan_samples, dtype=np.float32), 0.0, 0.2))


if __name__ == '__main__':
    unittest.main()
