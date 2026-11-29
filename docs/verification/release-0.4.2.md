# 0.4.2 发行验收

2026-11-30，Apple Silicon，macOS 26.6.2。本版合入 #96 与 #97（纯数字静音块短路、MOSS 泄漏结构标签清理与未闭合尾句恢复、转写详情页按当前选中模型收口告警，以及 48/44.1 kHz 亚帧尾块与零帧输出校验）。

- **测试。** XCTest 5 项通过；Swift Testing 95 项通过；Python 本地 runner 回归在系统 Python 下 `test_local_runner.py` 10 项通过（1 项因未安装 MOSS 跳过），在本机锁定 MOSS 运行时下 `test_*.py` 15 项全部通过（含 16 组真实 `parse_transcript` 正反例）。未运行 CI。
- **制品。** release 构建、嵌套 Developer ID 签名、Apple 公证 Accepted（`b9746dd0-060d-4ad7-8a0d-318954bbbf2f`）、DMG staple 和 Gatekeeper 检查通过。App 与 CLI 均为 0.4.2、build 11，CLI 的嵌入 plist 也已核对。独立 CLI 与 App helper 字节一致，转写资源目录相同。
- **消费。** 最终 DMG 内 helper 通过既有离线验收器检查（exit 0，总报告为 `PARTIAL`）。本轮未重新执行签名 App GUI 目视巡检与真实 MOSS 模型端到端推理。
- **更新。** 最终 DMG 通过现有 Sparkle 工具签名；生成的 feed、下载签名、公钥、版本、build、URL 与长度已由发行脚本核对。

真实豆包签名 App 重启补齐、物理采集与 AEC、设备/睡眠、跨 Space/全屏、macOS 14.2 实机及完整自动更新安装/重启周期继续沿既有验收记录追踪。

正式版已发布到 [GitHub Releases](https://github.com/patrick-fu/meetingtape/releases/tag/v0.4.2)。匿名下载的 DMG 与已公证候选及公开校验和一致，下载副本的 staple 与 Gatekeeper 检查通过。

DMG SHA-256：`43775847a95fb463727693f2a41b325df6a8799466d022e8fb43feb7c1884c0d`。
