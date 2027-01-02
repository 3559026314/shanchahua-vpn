import SwiftUI
import WebKit

/// App 内网页：验证页直接在 App 里打开，不再跳系统浏览器
struct VerifyWebSheet: View {
    let url: URL
    @Environment(\.presentationMode) private var presentation

    @State private var progress: Double = 0
    @State private var loading = true
    @State private var failed = false

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.04, blue: 0.07).ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("验证")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                    Button(action: { presentation.wrappedValue.dismiss() }) {
                        Text("完成")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Color(red: 0.52, green: 0.72, blue: 1.0))
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)

                ZStack(alignment: .top) {
                    VerifyWebView(url: url, progress: $progress, loading: $loading, failed: $failed)

                    if loading && progress > 0 && progress < 1 {
                        ProgressView(value: progress)
                            .progressViewStyle(LinearProgressViewStyle(tint: Color(red: 0.42, green: 0.62, blue: 1.0)))
                            .frame(height: 2)
                    }

                    if failed {
                        VStack(spacing: 10) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.system(size: 26))
                                .foregroundColor(Color.white.opacity(0.45))
                            Text("页面打不开，先确认已连上再试")
                                .font(.system(size: 12))
                                .foregroundColor(Color.white.opacity(0.55))
                        }
                        .padding(.top, 90)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct VerifyWebView: UIViewRepresentable {
    let url: URL
    @Binding var progress: Double
    @Binding var loading: Bool
    @Binding var failed: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.03, green: 0.04, blue: 0.07, alpha: 1)
        web.scrollView.backgroundColor = web.backgroundColor
        context.coordinator.observe(web)
        // sogou 的页面请求全部升级成 https，也就是一律走 443，不往 80 发
        let upgrade = """
        [{"trigger":{"url-filter":"^http://","if-domain":["*sogou.com"]},"action":{"type":"make-https"}}]
        """
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "sogou-https", encodedContentRuleList: upgrade) { list, _ in
            DispatchQueue.main.async {
                if let list = list { cfg.userContentController.add(list) }
                web.load(URLRequest(url: url))
            }
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        if web.url == nil { web.load(URLRequest(url: url)) }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let host: VerifyWebView
        private var obs: NSKeyValueObservation?

        init(_ host: VerifyWebView) { self.host = host }

        func observe(_ web: WKWebView) {
            obs = web.observe(\.estimatedProgress, options: [.new]) { [weak self] w, _ in
                guard let self = self else { return }
                DispatchQueue.main.async { self.host.progress = w.estimatedProgress }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let u = navigationAction.request.url, u.scheme == "http" {
                if var comp = URLComponents(url: u, resolvingAgainstBaseURL: false) {
                    comp.scheme = "https"
                    if let https = comp.url { webView.load(URLRequest(url: https)) }
                }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.host.loading = true
                self.host.failed = false
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.host.loading = false
                self.host.failed = false
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            DispatchQueue.main.async {
                self.host.loading = false
                self.host.failed = true
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            DispatchQueue.main.async {
                self.host.loading = false
                self.host.failed = true
            }
        }
    }
}
