# 0.4.5 发行验收

2026-12-10，Apple Silicon，macOS 26.6.2。本版合入 [#106](https://github.com/patrick-fu/meetingtape/pull/106)，将历史及中断录音的恢复流程改为后台低优先级自动执行并与“开始录音”彻底解耦，同时加固恢复目录安全检查、统一主录音按钮状态并保护更新安装与退出落盘。

- **测试。** `swift test` 的 XCTest 5 项通过，Swift Testing 汇总 167 项且无失败，6 项测试（含 `AutomaticMinutesLifecycle` 套件）按默认条件跳过。覆盖后台非阻塞自动恢复、零帧空目录原子清理、0.4.4 遗留偏好迁移、锚定 `O_NOFOLLOW` / FIFO 非阻塞锁与防半删回滚、中断告警在 `status == nil` / 外部恢复 / 会话切换时的状态收敛、并发大恢复与实时录音基准（10 s 恢复音频耗时 1.00 s，实时录音 `apmDegradations=0`、`nonStopInterruptions=0`），以及更新与退出落盘等待。
- **制品。** App 与 CLI 均为 0.4.5、build 14，已核对 CLI 的内嵌 plist。嵌套 Developer ID 签名通过；Apple 公证为 Accepted（`0a4b558b-4aec-437c-a31a-3e3b8977cb73`）。DMG 装订票据有效，DMG 与其中的 App 均通过 Gatekeeper 检查，来源为 `Notarized Developer ID`。
- **CLI。** 从最终 DMG 挂载副本运行 `verify-local.py`，17 步离线检查通过，退出码为 0，整体验收为 `PARTIAL`。独立压缩包中的 CLI 与 App helper 字节一致，解包后签名和版本检查通过，转写资源与 DMG 内的 CLI 及 App 资源一致。
- **待实测。** 全新安装后的 GUI 首次启动与授权、真实异常中断下的桌面端后台恢复与实时并发录音观测、物理音源断连和默认输入切换、睡眠唤醒、左右声道归属、3A 音质和双讲、macOS 14.2 实机，以及从旧版自动安装与重启。

| 制品 | SHA-256 |
| --- | --- |
| `MeetingTape-0.4.5-arm64.dmg` | `3cd8730b22d505f7945e1a8e5659604dabecef05781c5f62c21be6352f064d7b` |
| `MeetingTape-0.4.5-cli-arm64.tar.gz` | `f6e4dcab90cd5fcc7018aac38a15a5cf9b1dffca252792875b3d2b5d678cd0e1` |

[GitHub Release v0.4.5](https://github.com/patrick-fu/meetingtape/releases/tag/v0.4.5) 的 DMG、CLI 压缩包和校验清单均可匿名下载，下载副本与本地制品逐字节一致。下载的 DMG 再次通过装订票据与 Gatekeeper 检查。

`scripts/update-appcast.py` 核对了 App 内置的 Sparkle 公钥、feed 与 DMG 的 EdDSA 签名，以及条目的版本、build、URL 和文件长度。
