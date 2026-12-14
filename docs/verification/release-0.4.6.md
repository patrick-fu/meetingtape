# MeetingTape 0.4.6 (Build 15) Release Verification

Date: 2026-12-14

## Test & Build Verification

- `./scripts/build-apm.sh`: static APM build and 480-frame consumer passed (`minos 14.2`, `sdk 26.2`).
- `swift test`:
  - XCTest: `5` tests executed, `0` failures.
  - Swift Testing: `180` tests in `1` suite passed; environment-gated suite/tests skipped (`AutomaticMinutesLifecycle`, `liveCloudSyntheticRecordingStreamsRevisionsFinishesAndPersists()`, `aSlowLocalRunnerPublishesWhileCommittedAudioRemainsQueued()`, `localLiveSessionConsumesPacedSeparateAudioAndPersistsItsFinalTail()`, `minutesModelProducesCitedDecisionsFromIndependentTranscripts()`, `syntheticTextTranslationUsesSelectedProviderAndSkipsTargetLanguage()`, `automaticNotesWaitForTailAndRespectQuit(_:)`).
  - Real user Application Support files (`~/Library/Application Support/MeetingTape/`) verified unchanged via SHA-256 baseline.

## Signing, Notarization & Artifact Parity

- `./scripts/package-release.sh 0.4.6`:
  - Developer ID certificate: `Developer ID Application: Patrick Fu (9N7UKH59LC)`
  - Apple Notary (`CodingAgentMetricsNotary`): `Accepted` (`id: f517e05b-28e5-49e5-8abd-d6558d6eed6c`)
  - Stapled & validated DMG: `.build/distribution/0.4.6/MeetingTape-0.4.6-arm64.dmg`
- Mounted DMG `MeetingTape.app` & CLI checks:
  - `codesign --verify --deep --strict`: valid on disk and satisfies Designated Requirement.
  - `spctl -a -vv -t exec`: `accepted` (`source=Notarized Developer ID`).
  - `Info.plist`: `CFBundleShortVersionString=0.4.6`, `CFBundleVersion=15`, `SUPublicEDKey=mgZ4CAsyHJvtxnqoa5SG4fhw7HwxYy7s2UMfBSX9OT4=`.
  - `MeetingTape.app/Contents/Helpers/meetingtape`, unpacked `MeetingTape-0.4.6-cli-arm64.tar.gz` (`CLI/meetingtape`), and `.build/local/release/meetingtape` are byte-for-byte identical (SHA-256 `1bb3291fba370896b2a318b76d0ea2ea297da858f48f493970d4f522d048dd10`) and report `meetingtape 0.4.6`.
  - `python3 scripts/verify-local.py` on unpacked tarball CLI: `status=PARTIAL` (`17` offline CLI/synthetic recovery steps passed; real-device live capture, audio device changes, sleep/wake, long-session drift, and macOS 14.2 runtime remain unverified here).

## Artifacts & SHA-256

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| `MeetingTape-0.4.6-arm64.dmg` | 9217425 | `962847e7ca2c46beb0b116b23c567c4ce30e8b28234e42315a14188debb34f3d` |
| `MeetingTape-0.4.6-cli-arm64.tar.gz` | 1597458 | `a85659bbf1634e176c9c1341109fa9e8079f667ba7daa0938aa903e98d0f12d3` |
