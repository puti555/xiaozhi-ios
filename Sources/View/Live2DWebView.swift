import SwiftUI
import WebKit

/// 用自定义 scheme 把包内的形象页当成本地站点加载。
/// 直接 file:// 打不开 ES module / fetch，所以走 xz://local/。
final class Live2DSchemeHandler: NSObject, WKURLSchemeHandler {
    private var stopped = Set<ObjectIdentifier>()
    private let lock = NSLock()

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        var path = url.path
        if path.isEmpty || path == "/" { path = "/index.html" }
        path = path.removingPercentEncoding ?? path

        guard let root = Bundle.main.resourceURL?.appendingPathComponent("live2d") else {
            fail(urlSchemeTask, url: url, code: 1)
            return
        }
        let fileURL = root.appendingPathComponent(String(path.dropFirst()))
        guard fileURL.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path) else {
            fail(urlSchemeTask, url: url, code: 403)
            return
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            fail(urlSchemeTask, url: url, code: 404)
            return
        }

        let mime = Self.mimeType(fileURL.pathExtension)
        let resp = URLResponse(url: url, mimeType: mime,
                               expectedContentLength: data.count,
                               textEncodingName: Self.isText(mime) ? "utf-8" : nil)
        guard !isStopped(urlSchemeTask) else { return }
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        lock.lock(); stopped.insert(ObjectIdentifier(urlSchemeTask)); lock.unlock()
    }

    private func isStopped(_ t: WKURLSchemeTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped.contains(ObjectIdentifier(t))
    }

    private func fail(_ t: WKURLSchemeTask, url: URL, code: Int) {
        guard !isStopped(t) else { return }
        let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)
        if let resp = resp { t.didReceive(resp) }
        t.didFinish()
    }

    private static func isText(_ mime: String) -> Bool {
        mime.hasPrefix("text/") || mime.contains("json") || mime.contains("javascript")
    }

    static func mimeType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html"
        case "js", "mjs": return "text/javascript"
        case "css": return "text/css"
        case "json": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "moc3": return "application/octet-stream"
        case "wasm": return "application/wasm"
        default: return "application/octet-stream"
        }
    }
}

struct Live2DWebView: UIViewRepresentable {
    @ObservedObject var xz: XiaoZhi

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.setURLSchemeHandler(Live2DSchemeHandler(), forURLScheme: "xz")

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.allowsLinkPreview = false
        wv.isUserInteractionEnabled = true
        xz.webView = wv

        if let url = URL(string: "xz://local/index.html") {
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
