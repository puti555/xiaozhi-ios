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
            XZLog("XZ-HTTP 404 \(path)")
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
        XZLog("XZ-HTTP 200 \(path) \(data.count)B \(mime)")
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
        if let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil) {
            t.didReceive(resp)
        }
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

/// 把网页里的 console / 报错转到系统日志，真机和 CI 都能查。
final class WebLogBridge: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                              didReceive message: WKScriptMessage) {
        XZLog("XZ-JS \(message.body)")
    }

    static let hook = """
    (function () {
      function send(t) { try { window.webkit.messageHandlers.xzlog.postMessage(String(t)); } catch (e) {} }
      window.__xzlog = send;
      send('script-start ' + location.href);
      var ol = console.log, oe = console.error, ow = console.warn;
      console.log = function () { send('log ' + Array.prototype.join.call(arguments, ' ')); ol && ol.apply(console, arguments); };
      console.warn = function () { send('warn ' + Array.prototype.join.call(arguments, ' ')); ow && ow.apply(console, arguments); };
      console.error = function () { send('err ' + Array.prototype.join.call(arguments, ' ')); oe && oe.apply(console, arguments); };
      window.addEventListener('error', function (e) {
        send('onerror ' + e.message + ' @' + (e.filename || '') + ':' + e.lineno + ':' + e.colno);
      });
      window.addEventListener('unhandledrejection', function (e) {
        var r = e.reason;
        send('reject ' + (r && (r.stack || r.message) ? (r.stack || r.message) : r));
      });
    })();
    """
}

final class WebCoordinator: NSObject, WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        XZLog("XZ-WEB didFinish")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        XZLog("XZ-WEB didFail \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        XZLog("XZ-WEB provisionalFail \(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        XZLog("XZ-WEB 内容进程被杀，重新加载")
        if let url = URL(string: "xz://local/index.html") {
            webView.load(URLRequest(url: url))
        }
    }
}

struct Live2DWebView: UIViewRepresentable {
    @ObservedObject var xz: XiaoZhi
    /// 主题底色：WebView 自身底色调成同色，浅色主题才不会有黑边
    var backdrop: Color = .black

    func makeCoordinator() -> WebCoordinator { WebCoordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.setURLSchemeHandler(Live2DSchemeHandler(), forURLScheme: "xz")

        let uc = WKUserContentController()
        uc.add(WebLogBridge(), name: "xzlog")
        uc.addUserScript(WKUserScript(source: WebLogBridge.hook,
                                      injectionTime: .atDocumentStart,
                                      forMainFrameOnly: true))
        cfg.userContentController = uc

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.isOpaque = false
        wv.backgroundColor = UIColor(backdrop)
        wv.scrollView.backgroundColor = UIColor(backdrop)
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

    func updateUIView(_ uiView: WKWebView, context: Context) {
        let bg = UIColor(backdrop)
        if uiView.backgroundColor != bg {
            uiView.backgroundColor = bg
            uiView.scrollView.backgroundColor = bg
        }
    }
}
