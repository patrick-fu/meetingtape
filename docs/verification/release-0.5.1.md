# MeetingTape 0.5.1 (Build 17) release verification

2026-12-16 · Apple Silicon · macOS 14.2 deployment target

## Update behavior

- The signed app inside the DMG enables automatic checks with a 28,800-second interval. Both automatic download settings are off. Signed feeds and verification before extraction remain required.
- A headless Sparkle 2.10.1 probe used the packaged preferences and isolated bundle identifiers. Fresh settings, disabling and re-enabling checks, and an existing opt-out all preserved the intended behavior. An existing download opt-in could not override the new policy.
- With a simulated older build against the signed production feed, dismissing the offer scheduled another check after 28,800 seconds. The probe triggered additional checks immediately to verify that skipping suppressed automatic offers and that checking manually rediscovered the release. No disk image download started.

## Build and distribution

- 5 XCTest cases and 191 Swift Testing cases passed. Three window-based tests were excluded. Tests requiring external providers and local model installations remained gated.
- Apple accepted notarization submission `70d9547c-e780-4f41-ae7f-63b1fef8bed5`. Stapling and signature checks passed. Gatekeeper accepted the disk image and mounted app.
- The CLI in the archive, the mounted CLI and the embedded helper are byte-identical and report 0.5.1. All 17 offline CLI checks passed, including synthetic recovery. The device report remains partial.
- The desktop app was not launched. Visible reminders, actual installation and relaunch, existing in-flight updates, live recording, hardware changes, sleep and wake, long-session drift and the minimum OS runtime remain unverified.

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| MeetingTape-0.5.1-arm64.dmg | 10241732 | `0864d18f33a23b67b182845cc7e2d89da27b7f6736e95485ef5cd5f69c3592f5` |
| MeetingTape-0.5.1-cli-arm64.tar.gz | 1634401 | `b0323404741d47268134a2a5310a59f534ede20b6376664446844bea5267e7e6` |

## Public downloads and Sparkle feed

The [v0.5.1 release](https://github.com/patrick-fu/meetingtape/releases/tag/v0.5.1) points to `e75ed5b3e80d45adbed041762f7f38f330fcdbe3`. Anonymous downloads of the two packages and checksum file matched the local artifacts byte for byte. The downloaded image and mounted app passed Gatekeeper assessment. The downloaded CLI passed all 17 offline checks.

The signed appcast references the verified 10,241,732-byte image for build 17. Feed and enclosure signatures passed verification.
