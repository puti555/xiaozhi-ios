# Mac 端编译未签名 IPA 手册

> 目标：在租来的 Mac mini（M4 / M6，arm64）上，由豆包远程操作编译出 **未签名 IPA**，用户再用全能签 / Sideloadly 自签安装。
> 本工程源码**不上传** GitHub / Gitee 或任何托管平台，只在 Mac 本地。
> **首版只面向国内用户**：服务器沿用国内节点，界面简体中文；海外可达性、跨境延迟、海外上架、多语言均留待后续版本，本版不做、不为此适配。

## 1. 前置环境

- macOS 13+（建议最新正式版），Xcode 15+，Command Line Tools 已装。
- Homebrew；`xcodegen`（脚本会自动 brew 安装，失败则手动 `brew install xcodegen`）。
- 可访问 SPM 源（github.com / Apple 源）；若网络受限，按第 5 节换纯 Swift Opus 备选。
- 编译期不需要 Apple ID、不需要开发者证书（全程未签名）。

## 2. 把工程送到 Mac（不走代码托管）

1. Linux 侧把 `work3/ios/` 整个打成压缩包：`ios.zip`（含 `Sources/ Resources/ docs/ scripts/ project.yml`）。
2. 通过网盘 / 本地直传 /  U 盘传到 Mac，解压到固定目录，例如 `~/XzDaoDao/`。
3. **不要** `git push` 到任何远端仓库；不要在 GitHub Actions / 云端 CI 编译。

## 3. 首次编译

```bash
cd ~/XzDaoDao
bash scripts/build_ipa.sh
```

脚本依次：检查 xcodegen → `xcodegen generate` → 解析 SPM 依赖 → 未签名 Archive → 重打包 `build/XzDaoDao-unsigned.ipa`。

### 3.1 打包前必补的默认配置
- **默认 OTA 服务器地址**：安卓 `DEF_OTA` 是混淆串、运行时解码。打包前从安卓真机「服务器」设置或安装包读出解码后的默认地址，填入工程（建议 `Resources/Info.plist` 的 `DefaultOtaURL`，或 `AppModel.start` 的默认参数）。**不在源码里落明文敏感地址以外的硬编码**。
- **Opus 编解码**：当前 `AudioCodec` 为 `PlaceholderCodec`（直通），出可语音版本前必须接真实 Opus（见第 4 节）。

## 4. 必接项（骨架 → 可跑通语音）

### 4.1 Opus 编解码
- 首版骨架工程**暂不声明 SPM Opus 依赖**（`PlaceholderCodec` 直通），`project.yml` 无 packages；这样 Mac 首编不依赖网络拉包。接真实编解码时，再在 `project.yml` 加回依赖并实现 `AudioCodec`。
- 上行：`AudioEngine.startMic` 回调的 16kHz 单声道 Int16 PCM，按 960 样本 / 帧打包，Opus 编码后 `socket.sendAudio`。
- 下行：`AppModel.socketAudio(_:)` 收到 Opus 帧，`codec.decode(opus:sampleRate:)` 得到 PCM，送 AVAudioEngine 播放；下行采样率按服务端 `hello` 帧 `audio_params.sample_rate` 重建解码器。
- SPM 主选：`sbooth/opus-binary-xcframework`（模块名 `opus`）。
- 备选（主选不可达时）：纯 Swift `Concentus`（无需 C 库、跨平台），在 `AudioCodec` 内包一层即可。

### 4.2 下行播放接通
- `AudioEngine` 已搭好播放器骨架：`AVAudioPlayerNode` + Int16 单声道格式 + `scheduleBuffer`；待 Opus 解码接通后即可出音。
- `tts` 帧 `state=stop` 时排空播放器；`abort` 时立即停播。

### 4.3 素材中文名与主题档位核对
- `ThemeCatalog.themes` 已对齐安卓 `MainActivity` 3840 行 `bk/bn` 顺序（nezha=小吒、zhidong=知冬、lanjian=蓝笺、leizong=主播、girl=小棉、trump=小柏、bigeyedyn=青芽、neon=光环、alien=绿眸星宝、astro=银盔宇航、nova=星环能量体、genius=天才童声、naituan=奶气萌娃、meteor=流星雨、longwan=龙婉、longcheng=龙橙）。
- 主题档位对齐安卓 `builtinThemeLevel`：neon=Lv2、nova=Lv3、meteor=Lv4，其余开放；`AccountStore.themeLock` 与此一致。
- 逐帧核验：包围盒中心 / 主体高宽一致、无错位重影；表情帧原生透明底，白底帧丢弃。

### 4.4 回声消除与打断真机核对（对照官方 iOS 参考包）
- AEC 链路：会话 `PlayAndRecord + GameChat`，`inputNode.setVoiceProcessingEnabled(true)` 已开；播放器必须先 attach 进引擎再启动，否则 AEC 缺参考信号。
- 扬声器与蓝牙耳机两种路由下，回声都不回灌给对方；小智播放中途开口能即时打断。
- 打断 VAD 参数 `rmsThreshold`、`bargeHoldFrames` 在 8 Plus / 13 Pro Max 上分别调：太灵敏易误触，太钝打断不及时。
- 打断后无残留播放、无重复聆听；掉线转灰有缓冲，间隙不误判。
- 同场景对照官方参考 IPA 复测一遍，体验对齐后再封版。

## 5. 常见排错

| 现象 | 处理 |
|---|---|
| `xcodegen: command not found` | `brew install xcodegen`；无 brew 先装 Homebrew。 |
| SPM resolve 卡在 github.com | 切网络 / 代理；或按 4.1 换 Concentus，删掉 `project.yml` 的 `opus` package 与依赖。 |
| 编译报 `No such module 'opus'` | 确认 `xcodebuild -resolvePackageDependencies` 成功；Product 名与模块名一致。 |
| WebView 形象空白 | 确认 `Resources/avatar/index.html` 随包；`loadFileURL` 的只读目录指向 `avatar/`。 |
| 麦克风无权限 | Info.plist 已含 `NSMicrophoneUsageDescription`；真机首启允许麦克风。 |
| 连接失败 / 无音频 | 先在账号面板 / 服务器设置核对默认 OTA 地址；见 `AppModel.error` 提示。 |

### 5A. 本次复查已修复的问题

- 播放器节点挂载改为幂等：重连 / 二次开麦不再重复 `attach`，避免引擎报错。
- 采集启动幂等：`startMic` 在运行中直接返回，避免 tap 重复安装。
- 打断 VAD 回调统一回主线程，不再跨线程改 `@Published` 状态。
- 云端请求失败回调也回主线程，`ObservableObject` 不再后台刷新。
- OTA 地址规范化尾斜杠，避免网关 301 把 POST 降级成 GET。
- `Info.plist` 补后台音频模式 `UIBackgroundModes = audio`。
- 下行 PCM 缓冲改为非交织，与 `int16ChannelData` 配套。
- 对话模式标记 `@Published`，分段控件选择可驱动视图刷新。
- **云端字段契约对齐服务端实读**：兑换 / 上报 body 用驼峰 `deviceId`、`appVersion`、`platform=ios`（旧错写成 `device_id/client_id`）；响应按嵌套 `growth.days / growth.invites` 取数；兑换结果先读 `ok`，失败展示服务端 `msg`。
- 主题 id↔中文名、主题锁档位按安卓基线重排（见 4.3）。
- 麦克风按钮移除与屏幕长按重复的 1.5s 进设置手势，避免手势竞争。

### 5B. 首编译易卡点（Linux 侧无法验证，Mac 上先看这里）

- **Opus 模块**：首版骨架无 SPM 依赖，不链接 opus；接真实编解码加回依赖后，若报 `No such module 'opus'`，核对 product 名；不可达就换 Concentus。
- **voice-processing 格式**：开 `setVoiceProcessingEnabled` 后 input format 可能被系统改写，采集 tap 用 `inputNode.outputFormat`，不要手写死采样率；若 `int16ChannelData` 取空，按实际 format 调整取数方式。
- **WebView 资源**：`Bundle.main.resourceURL/avatar/index.html` 必须随包；形象空白先查资源是否打进 bundle。
- **下行采样率**：引擎默认 format 与下行 16kHz 不一致时，补 `AVAudioConverter` 转换，避免播放变调 / 无声。
- **上行采集格式转换（必接）**：`inputNode.outputFormat` 通常是设备原生 Float32 / 44.1k 或 48k 双声道，`int16ChannelData` 在此格式下为 `nil`，`pcmData` 会取空导致上行无声。真机上需用 `AVAudioConverter` 把采集缓冲转成 16kHz 单声道 Int16，再交编解码与 VAD；VAD 的 RMS 也按转换后的 Int16 计算。
- **手势竞争**：麦克风按钮上 0.5s / 2s 长按并存，真机上若误触，按规格 10 调整手势判定优先级；进设置面板由屏幕 1.5s 长按承担。

## 6. 产物核验清单

出包后逐项核对：
- [ ] `build/XzDaoDao-unsigned.ipa` 存在，`unzip -l` 内含 `Payload/XzDaoDao.app`。
- [ ] `Info.plist`：`CFBundleIdentifier = com.xz.daodao`，`CFBundleShortVersionString = 10.319`，`CFBundleVersion = 419`，竖屏，麦克风权限说明在。
- [ ] 资源齐全：`avatar/`（88 个文件）、`btn/`（12 张纹理）、`licenses/`。
- [ ] 包内无明文私钥 / 签名指纹 / 调试符号；无无授权模型、字体、音乐。
- [ ] 第三方 JS 库授权：`pixi.min.js`、`three-vrm.bundle.min.js` 为 MIT，需随包保留许可文本；`live2dcubismcore.min.js / core5.min.js` 为 Live2D Cubism Core 专有授权，启用 2D 模型前先核授权条款；首版若模型外置不启用，可先不打包这些 JS。
- [ ] 记录 IPA 的 `sha256` 与 `fileSize`，写入台账（与安卓台账口径一致）。

## 7. 自签安装（交付用户）

- 未签名 IPA 不能直接装机；用户用全能签（或 Sideloadly / AltStore）导入后自签。
- 交付物只给 IPA 本体 + 一张界面预览（主界面 / 设置面板 / 账号面板截图或设计图），不发临时直链当正式入口。

## 8. 与安卓 v10.319 对齐核对

- [ ] 协议帧：hello / listen(start/stop, mode) / abort(barge_in) / 二进制音频；下行 hello / goodbye / stt / llm / tts / listen / alert。
- [ ] 音频：Opus 16kHz 单声道 60ms / 960 帧。
- [ ] 三模式 manual / auto / realtime；打断上行 abort。
- [ ] 状态机 idle / connecting / online / reconnecting / paused；灯色绿 / 粉 / 橙 / 灰。
- [ ] 手势：轻点打断 / 0.5s 暂停继续 / 2s 强制重连 / 1.5s 长按屏幕进设置。
- [ ] 等级双轨门槛、福利档位、主题锁、确权不溯及既往（`AccountStore` 与服务端对称）。
- [ ] 权益 / 主题 / 按钮风格文案对照安卓下载页与账号面板。

## 9. 首版缺口（后续迭代，不阻塞出包）

- Live2D Cubism 4/5 原生引擎、VRM 三维模型（当前随 WebView JS 桥复用，模型外置目录后补）。
- 主题商店远程拉取、导入本地图片 / 字体、模型名额扩展、分享海报、诊断日志导出。
- 视频背景首版先接静态 webp，视频随 WebView 能力后补。
