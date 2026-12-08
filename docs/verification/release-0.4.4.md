# 0.4.4 发行验收

2026-12-09，Apple Silicon，macOS 26.6.2。本版合入 [#103](https://github.com/patrick-fu/meetingtape/pull/103)，消除实时字幕存储写放大、桌面端空闲 CLI 子进程轮询风暴及冗余音频/窗口刷新。

- **测试。** `swift test` 的 XCTest 5 项通过，Swift Testing 汇总 140 项且无失败，6 项按默认条件跳过。覆盖实时字幕缓存与追加日志、多实例文件锁单调合并、空闲零子进程与自愈目录监听、2 小时等效字幕基准（375 段 / 25,000 次修订，总写入 25.14 MiB，主档写 378 次，更新延迟 p50 0.35 ms / p95 0.59 ms / p99 1.06 ms），以及音频 `manifest.json` 快速路径与窗口状态比对。
- **制品。** App 与 CLI 均为 0.4.4、build 13，已核对 CLI 的内嵌 plist。嵌套 Developer ID 签名通过；Apple 公证为 Accepted（`a5740639-da53-4b79-ba55-12e884e0a044`）。DMG 装订票据有效，DMG 与其中的 App 均通过 Gatekeeper 检查，来源为 `Notarized Developer ID`。
- **CLI。** 从最终 DMG 挂载副本运行 `verify-local.py`，17 步离线检查通过，退出码为 0，整体验收为 `PARTIAL`。独立压缩包中的 CLI 与 App helper 字节一致，解包后签名和版本检查通过，转写资源与 DMG 内的 CLI 一致。
- **待实测。** 全新安装后的 GUI 首次启动与授权、真实长录音下桌面端空闲与实时字幕功耗/磁盘观测、物理音源断连和默认输入切换、睡眠唤醒、左右声道归属、3A 音质和双讲、macOS 14.2 实机，以及从旧版自动安装与重启。

| 制品 | SHA-256 |
| --- | --- |
| `MeetingTape-0.4.4-arm64.dmg` | `f428ffa90b68ff491e3e89a0e2f8b3a30ff0fe3919a7fa07311cfbc5d55ba005` |
| `MeetingTape-0.4.4-cli-arm64.tar.gz` | `24879c47a948e21159b8c2e557836123b723fcf7cf450dd4381c142609349603` |

[GitHub Release v0.4.4](https://github.com/patrick-fu/meetingtape/releases/tag/v0.4.4) 的 DMG、CLI 压缩包和校验清单均可匿名下载，下载副本与本地制品逐字节一致。下载的 DMG 再次通过装订票据与 Gatekeeper 检查。

`scripts/update-appcast.py` 核对了 App 内置的 Sparkle 公钥、feed 与 DMG 的 EdDSA 签名，以及条目的版本、build、URL 和文件长度。
