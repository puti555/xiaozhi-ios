# 小智 iOS（复刻版 v2）

按你给的参考包 `xiaozhi.ipa` 重写的同功能客户端：**Live2D 雫（Hiyori）形象 + 语音对话 + 同一套 xiaozhi 协议**。

## 和参考包对齐的部分

| 能力 | 实现 |
|---|---|
| 形象 | WKWebView + Pixi 6.5 + pixi-live2d-display（Cubism 4），模型 `Hiyori`，满屏竖切贴底 |
| 口型 | 说话时 `ParamMouthOpenY = |sin(8t)| × 0.8`（与参考包同一公式） |
| 上行 | AVAudioEngine 采集 → 重采样 16 kHz 单声道 Int16 → 960 样本/帧（60 ms）→ Opus(VOIP) |
| 下行 | Opus 解码 → 按服务端 `audio_params.sample_rate` 连续排进 AVAudioPlayerNode |
| 会话 | `playAndRecord + gameChat`（系统级回声消除） |
| 传输 | `wss` 长连接；`hello` 报文与参考包逐字一致 |
| 协议 | `listen` start/stop（`manual` / `realtime`）、`abort`、`stt` / `tts` / `llm` / `iot` |
| 断句 | 本地 RMS 静音判定（0.9 s），说完自动结束聆听 |
| 绑定 | OTA 返回 `activation.code` → 页面显示验证码，绑定后 3 s 轮询自动连上 |
| 公告 | `Announcement-TimeStamp` 请求头 + 本地已读时间戳 |
| 设置 | 连接虾哥服、服务器地址、OTA 地址、MAC、音色音量、经典/实时模式、快捷指令拓展 |

## 与参考包的有意差异

- 包名 `com.huihongcloud.xiaozhi2`，可与原包共存，不会互相覆盖。
- 形象页用 `xz://` 自定义 scheme 本地加载，不额外内置 GCDWebServer（少一个二进制依赖）。
- UI 用 SwiftUI 重画（黑底 + 底部字幕 + 圆形麦克风），交互等价但更干净。

## 编译

- 云端：推送到 `v2` 分支，GitHub Actions 自动出未签名 IPA（Artifact `xiaozhi-ipa-*`）。
- 本机 Mac：`bash scripts/build_ipa.sh`，产物 `build/XiaoZhi-unsigned.ipa`。
- 自签：Sideloadly / 全能签，免费 Apple ID 7 天需重签。

## 版权

- Pixi.js、pixi-live2d-display：MIT。
- Live2D Cubism Core、Hiyori 模型：Live2D 官方素材，商用需按 Live2D 授权条款取得许可。
