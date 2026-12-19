# MeetingTape 0.5.2 (Build 18) release verification

2026-12-20 · Apple Silicon · macOS 14.2 deployment target

## Transcription fix

- MOSS silence hallucinations and sub-budget repetition loops were reproduced with the installed 4-bit MOSS runtime.
- AAC silence hallucinations were removed while the real `Hi.` segment remained.
- A real MeetingTape recording chunk kept all 8 normal segments.
- Normal repeated phrases and segmented decimal values remain publishable.

## Build and distribution

- Python transcription tests: 26 passed with the installed MOSS runtime.
- Swift `TranscriptTests`: 15 passed.
- Real MOSS and `TranscriptionManager` end-to-end checks passed for AAC silence and a real meeting chunk.
- APM static build and the 480-frame consumer check passed.
- Release CLI offline acceptance completed with status `PARTIAL`. Synthetic recovery and command checks passed. Real-device capture, device changes, sleep/wake, long-session drift and macOS 14.2 runtime remain unverified.
- Apple notarization submission `eb7fddae-4852-4435-b2b6-8738614f0e0b` was `Accepted`. DMG stapling, stapler validation and Gatekeeper assessment passed.

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| MeetingTape-0.5.2-arm64.dmg | 10234626 | `0f4fb5df81f64a9414634d3d3e01058a3d4f2f184dc3fb7d8ce800ac1e633634` |
| MeetingTape-0.5.2-cli-arm64.tar.gz | 1638926 | `619442988c4c2ecb955b9396cc2c9c93b2bcf868276e53779abcf86dabdcc62b` |

## Public downloads and Sparkle feed

The [v0.5.2 release](https://github.com/patrick-fu/meetingtape/releases/tag/v0.5.2) contains the DMG, CLI archive and checksum file. Anonymous downloads matched the local artifacts byte for byte and both checksums passed.

The signed `docs/appcast.xml` references the verified 0.5.2 DMG and build 18. The public Pages feed still needs to be checked after the repository push and deployment completes.
