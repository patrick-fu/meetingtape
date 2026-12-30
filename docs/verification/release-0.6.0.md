# MeetingTape 0.6.0 (build 19) release verification

2026-12-31 · Apple Silicon · macOS 14.2 deployment target

## Recording and playback

- The desktop app and CLI share the incremental encoder. A synthetic 4,670.75-second session with raw microphone audio enabled took 44 ms to finish exporting, down from 32.03 seconds with the previous export path on the same machine. This measures finalization after synthetic capture. It excludes hardware shutdown.
- Both AAC channels decoded to the expected frame count. The original microphone file matched the raw samples. A delayed encoder, missing temporary files, low disk space thresholds, discontinuities, recovery after termination and exclusion of uncommitted audio were exercised with fixtures.
- Synthetic meetings covered citation lookup, direct playback, navigation, waveform seeking, long titles, bilingual captions and audio source interruptions. The 2,800-segment desktop exercise completed with a 17.59 ms p95 scroll step.

## Build and distribution

- The serial test run used the release helper and legacy Swift test discovery. Five XCTest cases passed. Swift Testing reported 197 tests with six environment-dependent skips and no failures.
- The packaged CLI completed all 37 offline verification steps. The result remains PARTIAL because live capture, hardware changes, sleep and wake, long-session drift and macOS 14.2 hardware remain unverified.
- Apple accepted notarization submission 67f9cc01-fbff-40be-8faa-26a493ea1ca7. Independent ticket validation and Gatekeeper assessment passed for the disk image. The mounted app passed strict code signature verification and Gatekeeper assessment.
- Anonymous downloads from the [0.6.0 release](https://github.com/patrick-fu/meetingtape/releases/tag/v0.6.0) matched the signed disk image, CLI archive and checksum file. The CLI matched the bundled helper. Sparkle verified the update feed and disk image signatures before publication.

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| MeetingTape-0.6.0-arm64.dmg | 10310637 | 799bd65d053821248674281c2b7520fd9bfd15e8a5bd8e6100be0595ebd6576e |
| MeetingTape-0.6.0-cli-arm64.tar.gz | 1642402 | 60683d9153abf77ad0394ebfd443530bea62a7db226c2f4237e391994cea1d2f |
