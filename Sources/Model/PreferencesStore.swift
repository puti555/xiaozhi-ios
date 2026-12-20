import Foundation
import Combine

/// 主题、按钮风格与界面 / 对话偏好持久化（对齐安卓 K_* 键）。
final class PreferencesStore: ObservableObject {
    static let shared = PreferencesStore()
    private let ud = UserDefaults.standard

    private init() { load() }

    // 形象与风格
    var theme: String = "lanjian"
    var btnStyle: String = "cn"
    var bgColor: String = ""
    var chatBgAlpha: Double = 0.0

    // 字幕
    var capColor: String = ""
    var capSize: Double = 0.0
    var capFont: String = ""

    // 面板
    var panelAlpha: Double = 0.0
    var panelColor: String = ""
    var panelHaptic: Bool = true
    var panelCameraFollow: Bool = true

    // 边缘柔光
    var edgeGlow: Bool = true
    var glowScheme: String = "auto"
    var glowBright: Double = 0.0
    var glowSpread: Double = 0.0
    var glowInner: Double = 0.0
    var glowEdge: Double = 0.0
    var panelGlowOn: Bool = true
    var panelGlowColor: String = ""
    var panelGlowAlpha: Double = 0.0

    /// 语音服务器（OTA 地址）。默认用参考客户端的公共地址，用户可在设置里改。
    var serverURL: String = "https://api.tenclass.net/xiaozhi/ota/"

    // 对话
    var autoTalk: Bool = true
    var bargeIn: Bool = true
    var streamReply: Bool = true
    /// 自动打断默认关闭：没有回声消除时它只会变成"被自己的声音打断"（官方也承认这点）
    var autoBarge: Bool = false
    var bargeLevel: Double = 0.5
    var bargeHold: Double = 0.0
    var vol: Double = 1.0

    private func load() {
        serverURL = ud.string(forKey: "serverURL") ?? "https://api.tenclass.net/xiaozhi/ota/"
        theme = ud.string(forKey: "theme") ?? "lanjian"
        btnStyle = ud.string(forKey: "btnStyle") ?? "cn"
        bgColor = ud.string(forKey: "bgColor") ?? ""
        chatBgAlpha = ud.double(forKey: "chatBgAlpha")
        capColor = ud.string(forKey: "capColor") ?? ""
        capSize = ud.double(forKey: "capSize")
        capFont = ud.string(forKey: "capFont") ?? ""
        panelAlpha = ud.double(forKey: "panelAlpha")
        panelColor = ud.string(forKey: "panelColor") ?? ""
        panelHaptic = ud.object(forKey: "panelHaptic") as? Bool ?? true
        panelCameraFollow = ud.object(forKey: "panelCameraFollow") as? Bool ?? true
        edgeGlow = ud.object(forKey: "edgeGlow") as? Bool ?? true
        glowScheme = ud.string(forKey: "glowScheme") ?? "auto"
        glowBright = ud.double(forKey: "glowBright")
        glowSpread = ud.double(forKey: "glowSpread")
        glowInner = ud.double(forKey: "glowInner")
        glowEdge = ud.double(forKey: "glowEdge")
        panelGlowOn = ud.object(forKey: "panelGlowOn") as? Bool ?? true
        panelGlowColor = ud.string(forKey: "panelGlowColor") ?? ""
        panelGlowAlpha = ud.double(forKey: "panelGlowAlpha")
        autoTalk = ud.object(forKey: "autoTalk") as? Bool ?? true
        bargeIn = ud.object(forKey: "bargeIn") as? Bool ?? true
        streamReply = ud.object(forKey: "streamReply") as? Bool ?? true
        autoBarge = ud.object(forKey: "autoBarge") as? Bool ?? false
        bargeLevel = ud.double(forKey: "bargeLevel")
        if bargeLevel == 0 { bargeLevel = 0.5 }
        bargeHold = ud.double(forKey: "bargeHold")
        vol = ud.double(forKey: "vol")
        if vol == 0 { vol = 1.0 }
    }

    func persist() {
        ud.set(serverURL, forKey: "serverURL")
        ud.set(theme, forKey: "theme")
        ud.set(btnStyle, forKey: "btnStyle")
        ud.set(bgColor, forKey: "bgColor")
        ud.set(chatBgAlpha, forKey: "chatBgAlpha")
        ud.set(capColor, forKey: "capColor")
        ud.set(capSize, forKey: "capSize")
        ud.set(capFont, forKey: "capFont")
        ud.set(panelAlpha, forKey: "panelAlpha")
        ud.set(panelColor, forKey: "panelColor")
        ud.set(panelHaptic, forKey: "panelHaptic")
        ud.set(panelCameraFollow, forKey: "panelCameraFollow")
        ud.set(edgeGlow, forKey: "edgeGlow")
        ud.set(glowScheme, forKey: "glowScheme")
        ud.set(glowBright, forKey: "glowBright")
        ud.set(glowSpread, forKey: "glowSpread")
        ud.set(glowInner, forKey: "glowInner")
        ud.set(glowEdge, forKey: "glowEdge")
        ud.set(panelGlowOn, forKey: "panelGlowOn")
        ud.set(panelGlowColor, forKey: "panelGlowColor")
        ud.set(panelGlowAlpha, forKey: "panelGlowAlpha")
        ud.set(autoTalk, forKey: "autoTalk")
        ud.set(bargeIn, forKey: "bargeIn")
        ud.set(streamReply, forKey: "streamReply")
        ud.set(autoBarge, forKey: "autoBarge")
        ud.set(bargeLevel, forKey: "bargeLevel")
        ud.set(bargeHold, forKey: "bargeHold")
        ud.set(vol, forKey: "vol")
        objectWillChange.send()
    }
}
