# 小智叨叨 iOS（移植基线：安卓 v10.319 / build 419）

未签名 IPA 移植工程。Linux 云主机侧只做源码、素材与手册准备，**本机无 Xcode，不编译**；编译在租来的 Mac mini 上由豆包远程完成。

## 目录

```
ios/
├── project.yml              # XcodeGen 工程描述（bundleId com.xz.daodao，iOS 16.0+）
├── Sources/
│   ├── XzDaoDaoApp.swift    # 入口，开机自助恢复权益
│   ├── Model/
│   │   ├── AppModel.swift       # 状态机编排 / 灯色 / 情绪 / 字幕 / 保活看门狗
│   │   ├── VoiceSocket.swift     # OTA 探测 + 语音 WebSocket 协议帧
│   │   ├── CloudClient.swift    # CloudBase 兑换 / 权益 / 上报 / 版本清单
│   │   ├── AccountStore.swift   # 等级双轨 / 福利档位 / 主题锁 / 确权不溯及既往
│   │   ├── PreferencesStore.swift# 主题 / 按钮风格 / 界面与对话偏好持久化
│   │   ├── DeviceIdentity.swift # 设备 ID / 客户端 ID
│   │   └── AudioEngine.swift    # 采集 / 播放调度 + 编解码协议（占位待接 Opus）
│   └── View/
│       ├── MainView.swift        # 主界面：形象区 + 字幕 + 麦克风 + 边缘柔光
│       ├── AvatarWebView.swift   # 形象 WebView（复用安卓 avatar/index.html 与 JS 桥）
│       ├── MicButton.swift       # 麦克风圆钮 + 三档手势
│       ├── PanelCard.swift       # 自绘金窗容器（对齐安卓 overlay 金窗）
│       ├── SettingsSheet.swift   # 设置面板
│       ├── AccountSheet.swift    # 账号 / 等级 / 兑换
│       └── ThemeCatalog.swift    # 主题 / 按钮风格目录与锁态
├── Resources/
│   ├── Info.plist
│   ├── avatar/         # 形象页 + 主题图 + l2d/vrm JS 桥（88 文件）
│   ├── btn/            # 12 套按钮纹理
│   └── licenses/       # 开源许可
├── docs/
│   ├── 移植规格-v10.319.md
│   ├── 素材清单.md
│   └── Mac编译手册.md
└── scripts/build_ipa.sh # Mac 上出未签名 IPA
```

## 出包

见 `docs/Mac编译手册.md`。一句话：传到 Mac 后 `bash scripts/build_ipa.sh`，产物 `build/XzDaoDao-unsigned.ipa`。

## 当前状态 / 缺口

- **首版只面向国内用户**：服务器用国内节点，界面简体中文；海外可达性、跨境延迟、海外上架、多语言留待后续版本，本版不做。
- 协议帧、等级权益、主题风格、手势、状态机、灯色口径已与安卓 v10.319 对齐。
- 回声消除与打断按官方 iOS 参考包落地：PlayAndRecord + GameChat、voice-processing 系统 AEC、采集 RMS 能量 VAD 打断（规格 7A）；阈值与连续帧数待真机调参。
- **待接**：真实 Opus 编解码（当前 `PlaceholderCodec` 直通）；上行 / 下行音频格式 `AVAudioConverter` 转换（采集原生 Float32/48k → 16k Int16）；下行 PCM 播放链路已搭骨架，待解码接通出音。
- **待补**：默认 OTA 地址；Live2D / VRM 模型外置目录。
- 源码不推任何代码托管平台；包内不放无授权素材。
