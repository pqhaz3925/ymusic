import Foundation
import SwiftUI
import WebKit

/// Yandex Music's public "Yandex Music for iOS" OAuth client id (the one used by the
/// official app / MarshalX's python client). Implicit grant: the token comes back in
/// the redirect URL's fragment (`https://music.yandex.ru/#access_token=...`), so no
/// client secret is needed.
enum YandexOAuth {
    static let clientID = "23cabbbdc6cd418abb4b39c32c41195d"
    static let authorizeURL = URL(string:
        "https://oauth.yandex.ru/authorize?response_type=token&client_id=\(clientID)")!

    /// Pulls `access_token` out of either `#access_token=...&...` or `?access_token=...`.
    static func token(from url: URL) -> String? {
        token(fromString: url.absoluteString)
    }

    static func token(fromString rawString: String) -> String? {
        let raw = rawString.removingPercentEncoding ?? rawString
        guard let range = raw.range(of: "access_token=") else { return nil }
        let rest = raw[range.upperBound...]
        let value = rest.prefix { $0 != "&" && $0 != "#" && $0 != "?" }
        let trimmed = String(value).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A pasted token (or a whole redirect URL) if it looks like an OAuth token.
    static func sanitize(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let t = token(fromString: s) { s = t }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "=\"' "))
        guard s.count >= 20, s.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return s
    }
}

/// WKWebView that loads Yandex OAuth and intercepts `#access_token=...` on the redirect to
/// `music.yandex.ru` before the site's SPA strips the URL fragment.
///
/// (`ASWebAuthenticationSession` cannot be used here: Yandex redirects to `https://music.yandex.ru/`,
/// not a custom URL scheme, so an auth session never closes or hands back the fragment.)
struct TokenWebView: UIViewRepresentable {
    let onToken: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onToken: onToken) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // Grab `location.href` at document start before music.yandex.ru's JS strips `#access_token=`.
        let captureJS = """
        (function() {
            if (location.href && location.href.indexOf('access_token=') !== -1) {
                window.webkit.messageHandlers.ymToken.postMessage(location.href);
            }
        })();
        """
        config.userContentController.addUserScript(
            WKUserScript(source: captureJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        config.userContentController.add(WeakMessageHandler(context.coordinator), name: "ymToken")

        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        context.coordinator.observe(web)
        web.load(URLRequest(url: YandexOAuth.authorizeURL))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "ymToken")
    }

    /// Breaks the retain cycle between `WKUserContentController` and `Coordinator`.
    private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
        weak var target: Coordinator?
        init(_ target: Coordinator) { self.target = target }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if let href = message.body as? String { target?.check(href) }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let onToken: (String) -> Void
        private var done = false
        private var urlObservation: NSKeyValueObservation?

        init(onToken: @escaping (String) -> Void) { self.onToken = onToken }

        func observe(_ webView: WKWebView) {
            urlObservation = webView.observe(\.url, options: [.new]) { [weak self] web, _ in
                Task { @MainActor [weak self] in self?.check(web.url) }
            }
        }

        func stop() {
            urlObservation?.invalidate()
            urlObservation = nil
        }

        fileprivate func check(_ raw: String) {
            guard !done, let token = YandexOAuth.token(fromString: raw) else { return }
            done = true
            onToken(token)
        }

        private func check(_ url: URL?) {
            guard !done, let url, let token = YandexOAuth.token(from: url) else { return }
            done = true
            onToken(token)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url, YandexOAuth.token(from: url) != nil {
                check(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
            check(webView.url)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            check(webView.url)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            check(webView.url)
            guard !done else { return }
            webView.evaluateJavaScript("location.href") { [weak self] value, _ in
                guard let s = value as? String else { return }
                Task { @MainActor [weak self] in self?.check(s) }
            }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            // Keep target="_blank" links inside the same web view so redirects stay observable.
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
}
