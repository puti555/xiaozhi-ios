import SwiftUI
import WebKit

/// 形象 WebView：加载打包进 Bundle 的 `avatar/index.html`，复用安卓 Web 形象页与 JS 桥。
struct AvatarWebView: UIViewRepresentable {
    @ObservedObject var model: AppModel

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let web = WKWebView(frame: .zero, configuration: config)
        web.backgroundColor = .clear
        web.isOpaque = false
        web.scrollView.isScrollEnabled = false
        web.navigationDelegate = context.coordinator

        if let base = Bundle.main.resourceURL?.appendingPathComponent("avatar") {
            web.loadFileURL(base.appendingPathComponent("index.html"), allowingReadAccessTo: base)
        }
        context.coordinator.web = web
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        let c = context.coordinator
        c.syncCaption(model.caption)
        c.syncSpeaking(model.speaking)
        c.syncMood(model.mood)
        c.syncTheme(PreferencesStore.shared.theme)
        c.syncBgColor(PreferencesStore.shared.bgColor)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var web: WKWebView?

        // 主界面每秒都会因为采集计数刷新而重算 body，updateUIView 随之被调。
        // 这里做值比对，只有真的变了才推给页面，否则页面动画每秒重启 → 画面一闪一闪。
        private var lastCaption: String?
        private var lastSpeaking: Bool?
        private var lastMood: String?
        private var lastTheme: String?
        private var lastBg: String?

        private func js(_ call: String) {
            web?.evaluateJavaScript(call, completionHandler: nil)
        }

        private func quote(_ s: String) -> String {
            // 必须用 JSONEncoder：JSONSerialization 不接受字符串这种"顶层标量"，
            // 会直接抛 NSInvalidArgumentException（Swift 的 try? 拦不住 Objective-C 异常），
            // 表现就是 App 一打开就闪退。这里返回带引号的 JSON 字面量。
            if let d = try? JSONEncoder().encode(s),
               let str = String(data: d, encoding: .utf8) { return str }
            return "\"\""
        }

        func syncCaption(_ t: String) {
            guard t != lastCaption else { return }
            lastCaption = t
            js("AvatarAPI.setCaption(\(quote(t)))")
        }

        func syncSpeaking(_ b: Bool) {
            guard b != lastSpeaking else { return }
            lastSpeaking = b
            js("AvatarAPI.setSpeaking(\(b ? "true" : "false"))")
        }

        func syncMood(_ m: String) {
            guard m != lastMood else { return }
            lastMood = m
            js("AvatarAPI.setMood(\(quote(m)))")
        }

        func syncTheme(_ name: String) {
            guard name != lastTheme else { return }
            lastTheme = name
            js("AvatarAPI.setTheme(\(quote(name)))")
        }

        func syncBgColor(_ hex: String) {
            guard hex != lastBg else { return }
            lastBg = hex
            js("AvatarAPI.setBgColor(\(quote(hex)))")
        }
    }
}
