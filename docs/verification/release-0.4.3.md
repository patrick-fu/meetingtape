# 0.4.3 发行验收

2026-12-03，Apple Silicon，macOS 26.6.2。本版合入 [#100](https://github.com/patrick-fu/meetingtape/pull/100)，修复录音中音源重连，并在恢复保存完成后打开资料库中的录音。

- **测试。** `swift test` 的 XCTest 5 项通过，Swift Testing 汇总 105 项且无失败，6 项按默认条件跳过。覆盖音源独立重连、停止与重连竞态、看门狗超时和恢复面板状态。
- **制品。** App 与 CLI 均为 0.4.3、build 12，已核对 CLI 的内嵌 plist。嵌套 Developer ID 签名通过；Apple 公证为 Accepted（`3f76de30-0e39-43c2-8960-b33d4fd2237b`）。DMG 装订票据有效，DMG 与其中的 App 均通过 Gatekeeper 检查，来源为 `Notarized Developer ID`。
- **CLI。** 从最终 DMG 挂载副本运行 `verify-local.py`，17 步离线检查通过，退出码为 0，整体验收为 `PARTIAL`。独立压缩包中的 CLI 与 App helper 字节一致，解包后签名和版本检查通过，转写资源与 DMG 内的 CLI 一致。
- **待实测。** 全新安装后的 GUI 首次启动与授权、物理音源断连和默认输入切换、睡眠唤醒、左右声道归属、3A 音质和双讲、长录音漂移、macOS 14.2 实机，以及从旧版自动安装与重启。

| 制品 | SHA-256 |
| --- | --- |
| `MeetingTape-0.4.3-arm64.dmg` | `dc73b71e4c97885a0edc19ee2338609f0958b59b9323450edd39a639d9296736` |
| `MeetingTape-0.4.3-cli-arm64.tar.gz` | `2c27009a66f1580257b80d42c91246c75c1dc72ab420234a75e309403c15d2e6` |

[GitHub Release v0.4.3](https://github.com/patrick-fu/meetingtape/releases/tag/v0.4.3) 的 DMG、CLI 压缩包和校验清单均可匿名下载，下载副本与本地制品逐字节一致。下载的 DMG 再次通过装订票据与 Gatekeeper 检查。

`scripts/update-appcast.py` 核对了 App 内置的 Sparkle 公钥、feed 与 DMG 的 EdDSA 签名，以及条目的版本、build、URL 和文件长度。
