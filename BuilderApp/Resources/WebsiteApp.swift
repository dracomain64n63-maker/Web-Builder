import SwiftUI
import WebKit

@main
struct WebsiteApp: App {
    var body: some Scene {
        WindowGroup {
            BrowserView()
                .statusBarHidden(true)
        }
    }
}

struct BrowserView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true

        guard let configURL = Bundle.main.url(forResource: "WebsiteConfig", withExtension: "plist"),
              let data = try? Data(contentsOf: configURL),
              let propertyList = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: String],
              let address = propertyList["WebsiteURL"],
              let url = URL(string: address) else {
            assertionFailure("WebsiteConfig.plist is missing or invalid.")
            return webView
        }

        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
}
