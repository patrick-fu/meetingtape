# MeetingTape 0.5.0 (Build 16) release verification

2026-12-15 · Apple Silicon · macOS 14.2 deployment target

## Build and regression checks

- The static APM build and its 480-frame consumer passed.
- The first regression run passed 5 XCTest cases and 192 Swift Testing cases, including the full desktop library path and light and dark transcript layout.
- Two new tests reproduced lost numbering outside action items and false citation warnings when checking a task with a quoted source. After the fixes, 5 XCTest cases and 191 Swift Testing cases passed. The last run excluded the three window-based tests. Tests that depend on external models, credentials or live input remained gated.
- In isolated native windows with synthetic data, setup exposed the local speech recognizer and missing minutes model. The microphone interruption left the timer on one line. Two plain action items appeared in the filter and completing one left the other. At 820 × 600, Command-R selected the meeting title, confirmed by the screenshot and selected text. Focus metadata did not name the title field and the typing sequence stopped there.
- An export sheet run stopped on a test directory permission check. After correcting the fixture, the desktop exporter wrote and read back four Markdown files. Older versions identified the latest version, the reviewed copy showed only the corrected deadline, and the historical appendix reported its pending citation. The system save panel was not exercised.

## Distribution

The signed build used the verified APM library. The packaging script submitted the DMG for Apple notarization. Submission `09612a8d-9cf3-48db-81e3-bb2a81bc1cf1` was accepted. Stapling, signature validation and Gatekeeper assessment passed for the disk image and its mounted app.

The app reports 0.5.0 (16). The standalone CLI, CLI inside the disk image and embedded helper match byte for byte. CLI SHA-256 is `b9a93f9f60e56b51df48dfa30089b600e32be3f583a9f830c60d11f0fdb4768c`. The unpacked CLI passed all 17 offline checks, including synthetic recovery. The acceptance report remains partial. Real capture, hardware changes, sleep and wake, long-session drift, the minimum OS runtime, first launch of the final app and installing the update remain unverified.

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| MeetingTape-0.5.0-arm64.dmg | 10234111 | `1ef35a3a624c198d88c3a69ae98fa5d6ce407cbed7adf1e2050f7fc6870f455f` |
| MeetingTape-0.5.0-cli-arm64.tar.gz | 1634398 | `082af6b34ab43ef66702d26fa7cda153d855b457ed30977acc5c15e04f08683f` |

## Published downloads and update feed

The [v0.5.0 release](https://github.com/patrick-fu/meetingtape/releases/tag/v0.5.0) points to `2a3e012943af8c657aa5c9e2cacedaefb125ce60`. Anonymous downloads of both packages and the checksum file matched the local artifacts byte for byte. The downloaded image passed stapler and Gatekeeper validation, including the mounted app. The downloaded CLI passed the same 17 offline checks.

The signed Sparkle feed for build 16 references the verified 10,234,111-byte disk image. Both feed and enclosure signatures passed verification. The previous item remains available for build 15.
