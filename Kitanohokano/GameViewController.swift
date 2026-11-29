import UIKit
import WebKit

/// iOS host for the TyranoScript visual novel "極北の彼方 -BEYOND THE FAR NORTH-".
///
/// The Windows release is an Electron shell around a plain TyranoScript v5 web app, so the same
/// `www/` asset tree is bundled untouched and loaded into WKWebView.
///
/// It is served over loopback HTTP rather than loaded with `file://`: iOS 27 no longer exposes the
/// private `allowFileAccessFromFileURLs` preference (touching it aborts the app at launch), and
/// without it a file:// page cannot XHR its own scenario files. HTTP also gives `<video>` real
/// byte-range seeking, exactly like the Android build.
final class GameViewController: UIViewController {

    private var webView: WKWebView!
    private let store = SaveStore()
    private var server: AssetServer?

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupWebView()
        loadGame()
        startBootWatchdog()
    }

    deinit {
        server?.stop()
    }

    override var prefersStatusBarHidden: Bool { true }

    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscape }

    // MARK: - WebView

    private func setupWebView() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .default()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true

        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: bridgeSource(),
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true))
        controller.add(self, name: "appJs")
        configuration.userContentController = controller

        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = self
        webView.uiDelegate = self

        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func loadGame() {
        guard let www = Bundle.main.url(forResource: "www", withExtension: nil) else {
            showFatal("アセットが見つかりません。\nwww フォルダがアプリに含まれていません。")
            return
        }
        guard FileManager.default.fileExists(atPath: www.appendingPathComponent("index.html").path) else {
            showFatal("index.html が見つかりません。\nwww フォルダの中身を確認してください。")
            return
        }
        let server = AssetServer(root: www)
        do {
            try server.start()
        } catch {
            showFatal("ゲームサーバーを起動できませんでした。\n\(error)")
            return
        }
        self.server = server
        guard let url = URL(string: "http://127.0.0.1:\(server.port)/index.html") else {
            showFatal("内部 URL の生成に失敗しました。")
            return
        }
        webView.load(URLRequest(url: url))
    }

    /// Injected before any page script runs: the synchronous save map plus the same
    /// `appJsInterface` the Android build exposes, so `android-port.js` works unchanged.
    private func bridgeSource() -> String {
        var json = "{}"
        let saves = store.allSaves()
        if !saves.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: [saves], options: []),
           var text = String(data: data, encoding: .utf8) {
            text = String(text.dropFirst().dropLast()) // unwrap the single element array
            text = text.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                       .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            json = text
        }
        return """
        window.__portPlatform = 'ios';
        window.__iosSaves = \(json);
        window.appJsInterface = {
            writeSave: function (key, data) {
                try {
                    window.webkit.messageHandlers.appJs.postMessage({ op: 'write', key: String(key), data: String(data) });
                } catch (e) {}
            },
            readSave: function (key) {
                var map = window.__iosSaves;
                if (map && Object.prototype.hasOwnProperty.call(map, key)) { return map[key]; }
                return null;
            },
            finishGame: function () {
                try { window.webkit.messageHandlers.appJs.postMessage({ op: 'exit' }); } catch (e) {}
            }
        };
        """
    }

    // MARK: - Diagnostics

    /// If the engine never comes up (missing assets, broken bundle), say so instead of showing
    /// an endless black screen.
    private func startBootWatchdog() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self = self else { return }
            self.webView.evaluateJavaScript("typeof window.TYRANO") { result, _ in
                let value = result as? String ?? "undefined"
                if value == "undefined" {
                    self.showFatal("ゲームの初期化に失敗しました。\nwww フォルダ（約 870 MB）が"
                        + "アプリに含まれているか確認してください。")
                }
            }
        }
    }

    private func showFatal(_ message: String) {
        let alert = UIAlertController(title: "起動エラー", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func showExitHint() {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: "極北の彼方",
                                      message: "ホーム画面に戻ってアプリを終了してください。",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

// MARK: - Save bridge

extension GameViewController: WKScriptMessageHandler {

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "appJs",
              let body = message.body as? [String: Any],
              let op = body["op"] as? String else { return }

        switch op {
        case "write":
            if let key = body["key"] as? String, let data = body["data"] as? String {
                store.write(key: key, data: data)
            }
        case "exit":
            showExitHint()
        default:
            break
        }
    }
}

// MARK: - Navigation

extension GameViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        // Everything the game needs is local; never leave the app.
        if url.isFileURL || url.scheme == "about"
            || (url.scheme == "http" && (url.host == "127.0.0.1" || url.host == "localhost")) {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        NSLog("[Kitanohokano] navigation failed: %@", String(describing: error))
    }
}

// MARK: - JS dialogs

extension GameViewController: WKUIDelegate {

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        guard presentedViewController == nil else {
            completionHandler()
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        guard presentedViewController == nil else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }
}
