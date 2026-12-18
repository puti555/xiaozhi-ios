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

        func syncCaption(_ t: String) { js("AvatarAPI.setCaption(\(quote(t)))") }
        func syncSpeaking(_ b: Bool) { js("AvatarAPI.setSpeaking(\(b ? "true" : "false"))") }
        func syncMood(_ m: String) { js("AvatarAPI.setMood(\(quote(m)))") }
        func syncTheme(_ name: String) { js("AvatarAPI.setTheme(\(quote(name)))") }
        func syncBgColor(_ hex: String) { js("AvatarAPI.setBgColor(\(quote(hex)))") }
    }
}
