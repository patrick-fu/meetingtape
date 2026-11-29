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
    def transcribe(self, generate, parsed, duration=30.0, parse=None):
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
            return runner.transcribe('moss', Path('/fixture'), [], duration)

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


if __name__ == '__main__':
    unittest.main()
