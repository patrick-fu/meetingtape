# MeetingTape 0.6.1 (build 20) release verification

2026-12-31 · Apple Silicon · macOS 14.2 deployment target

## Bluetooth startup recovery

- Real-device verification on MacBook Pro M5 with Bluetooth headset `DoraG_DVT_00GB` (A2DP 44.1 kHz output, HFP 16 kHz input) reproduced two `AVAudioEngineConfigurationChangeNotification` transitions during startup over 3.86 seconds. The fixed build rebuilt the microphone engine automatically, locked onto 16 kHz mono HFP, recorded 13.48 seconds with zero alignment-queue overflow, and exported a valid 48 kHz stereo AAC `.m4a` (`ffmpeg -xerror` clean; microphone channel peak `-0.05 dB`, RMS `-27.97 dB`).
- Automated regression tests in `AudioCaptureTests` cover startup Bluetooth configuration change with >2.25 seconds of continuous 48 kHz system audio and 16 kHz HFP switchover, transient microphone open retry, immediate termination on fatal cleanup failure, and immediate reconnect from `health()`.

## Build and distribution

- Serial Swift tests (`bash scripts/test-swift.sh`) passed: 5 XCTest cases and 201 Swift Testing tests with no failures.
- Offline CLI verification (`scripts/verify-local.py`) completed all 37 steps against the Developer ID signed release helper.
- Apple accepted notarization submission `f704f8e7-468f-4d2b-a363-ad18041ec786`. Ticket validation, strict code signature verification, and Gatekeeper assessment passed for both the disk image and mounted `MeetingTape.app`.
- Anonymous downloads from the [0.6.1 release](https://github.com/patrick-fu/meetingtape/releases/tag/v0.6.1) matched the local signed disk image, CLI archive, and `SHA256SUMS.txt`. The standalone CLI matched the bundled helper. Sparkle verified both `appcast.xml` and the DMG Ed25519 signature before publication.

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| MeetingTape-0.6.1-arm64.dmg | 10309501 | 101ad23d37267adca273a437d3902c042e85ec3a6e92e3a2220c2ee80a313cd8 |
| MeetingTape-0.6.1-cli-arm64.tar.gz | 1642714 | f85353a5765bb1f8c5bfc5baac5125bed3c53c0bd6746dd4ae7831a4833f41f9 |
