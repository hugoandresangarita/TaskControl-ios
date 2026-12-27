import UIKit
import WebKit
import Network
import UserNotifications

@main
final class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var window: UIWindow?
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = MainController()
        w.makeKeyAndVisible()
        window = w
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

final class MainController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler {
    private var web: WKWebView!
    private let center = UNUserNotificationCenter.current()
    private let localFile = Bundle.main.url(forResource: "index", withExtension: "html")
    private let channel = "taskControlNotifications"
    private let pathMonitor = NWPathMonitor()
    private var networkAvailable: Bool? = nil

    private func publishNetwork() {
        guard let connected = networkAvailable, let web = web else { return }
        let value = connected ? "true" : "false"
        web.evaluateJavaScript("window.TC_NATIVE_NETWORK_ONLINE = \(value); if (window.onNativeNetworkChange) window.onNativeNetworkChange(\(value));", completionHandler: nil)
    }
    deinit { pathMonitor.cancel(); NotificationCenter.default.removeObserver(self) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 20/255, green: 43/255, blue: 45/255, alpha: 1)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.ignoresViewportScaleLimits = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.add(self, name: channel)
        web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.translatesAutoresizingMaskIntoConstraints = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.minimumZoomScale = 1
        web.scrollView.maximumZoomScale = 1
        web.scrollView.pinchGestureRecognizer?.isEnabled = false
        web.scrollView.bouncesZoom = false
        web.isOpaque = false
        web.backgroundColor = view.backgroundColor
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor)
        ])
        if let file = localFile {
            web.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        } else {
            showLoadError("No se encontró el archivo de TaskControl.")
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            DispatchQueue.main.async {
                self?.networkAvailable = connected
                self?.publishNetwork()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "taskcontrol.network"))
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    @objc private func becameActive() {
        publishNetwork()
        web?.evaluateJavaScript("window.dispatchEvent(new Event('focus'))", completionHandler: nil)
    }

    private func isLocal(_ url: URL?) -> Bool {
        guard let url = url, url.isFileURL, let file = localFile else { return false }
        return url.standardizedFileURL.path == file.standardizedFileURL.path
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if isLocal(navigationAction.request.url) {
            decisionHandler(.allow)
        } else if navigationAction.targetFrame?.isMainFrame == false {
            // Firebase Auth may use HTTPS helper iframes. They cannot use the native bridge.
            decisionHandler(navigationAction.request.url?.scheme == "https" || navigationAction.request.url?.scheme == "about" ? .allow : .cancel)
        } else {
            if navigationAction.navigationType == .linkActivated,
               let url = navigationAction.request.url, url.scheme == "https" {
                UIApplication.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        publishNetwork()
        webView.scrollView.minimumZoomScale = 1
        webView.scrollView.maximumZoomScale = 1
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let file = localFile { webView.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent()) }
    }

    private func showLoadError(_ text: String) {
        let alert = UIAlertController(title: "TaskControl Pro", message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Aceptar", style: .default))
        DispatchQueue.main.async { [weak self] in self?.present(alert, animated: true) }
    }

    private func reply(_ id: String, result: [String: Any] = [:], error: String? = nil) {
        var packet: [String: Any] = ["id": id, "result": result]
        if let error = error { packet["error"] = error }
        guard let data = try? JSONSerialization.data(withJSONObject: packet),
              let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.web.evaluateJavaScript("window.__tcNativeReply && window.__tcNativeReply(\(json))", completionHandler: nil)
        }
    }

    private func cacheURL() throws -> URL {
        let fm = FileManager.default
        let folder = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return folder.appendingPathComponent("TaskControlWorkspace-v1.json")
    }

    private func workspaceCache(_ method: String, _ id: String, _ options: [String: Any]) {
        do {
            let file = try cacheURL()
            switch method {
            case "cacheRead":
                guard FileManager.default.fileExists(atPath: file.path) else { reply(id); return }
                let data = try Data(contentsOf: file)
                guard data.count <= 50 * 1024 * 1024, let snapshot = String(data: data, encoding: .utf8) else {
                    reply(id, error: "Copia local inválida."); return
                }
                reply(id, result: ["snapshot": snapshot])
            case "cacheWrite":
                guard let snapshot = options["snapshot"] as? String,
                      let data = snapshot.data(using: .utf8), data.count <= 50 * 1024 * 1024 else {
                    reply(id, error: "Copia local demasiado grande."); return
                }
                try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var excluded = URLResourceValues()
                excluded.isExcludedFromBackup = true
                var mutableFile = file
                try mutableFile.setResourceValues(excluded)
                reply(id)
            case "cacheClear":
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                reply(id)
            default: reply(id, error: "Operación no disponible.")
            }
        } catch { reply(id, error: "No se pudo acceder a la copia local.") }
    }

    private func permission(_ id: String) {
        center.getNotificationSettings { [weak self] settings in
            let display: String
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: display = "granted"
            case .denied: display = "denied"
            default: display = "prompt"
            }
            self?.reply(id, result: ["display": display])
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == channel, message.frameInfo.isMainFrame,
              isLocal(web.url),
              let body = message.body as? [String: Any],
              let id = body["id"] as? String, id.count < 80,
              let method = body["method"] as? String else { return }
        let options = body["options"] as? [String: Any] ?? [:]
        switch method {
        case "cacheRead", "cacheWrite", "cacheClear": workspaceCache(method, id, options)
        case "checkPermissions": permission(id)
        case "requestPermissions":
            center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] _, error in
                if let error = error { self?.reply(id, error: error.localizedDescription) }
                else { self?.permission(id) }
            }
        case "getPending":
            center.getPendingNotificationRequests { [weak self] requests in
                let items = requests.compactMap { request -> [String: Int]? in
                    guard let number = Int(request.identifier), number > 0 else { return nil }
                    return ["id": number]
                }
                self?.reply(id, result: ["notifications": items])
            }
        case "cancel":
            let items = options["notifications"] as? [[String: Any]] ?? []
            let identifiers = items.compactMap { item -> String? in
                guard let n = item["id"] as? Int, n > 0 else { return nil }
                return String(n)
            }
            center.removePendingNotificationRequests(withIdentifiers: identifiers)
            center.removeDeliveredNotifications(withIdentifiers: identifiers)
            reply(id)
        case "schedule":
            guard let items = options["notifications"] as? [[String: Any]], items.count <= 60 else {
                reply(id, error: "Demasiados recordatorios."); return
            }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let fallback = ISO8601DateFormatter()
            var requests: [UNNotificationRequest] = []
            for item in items {
                guard let n = item["id"] as? Int, n > 0,
                      let schedule = item["schedule"] as? [String: Any],
                      let text = schedule["at"] as? String,
                      let date = formatter.date(from: text) ?? fallback.date(from: text) else {
                    reply(id, error: "Fecha de recordatorio inválida."); return
                }
                guard date.timeIntervalSinceNow > 0 else { continue }
                let content = UNMutableNotificationContent()
                content.title = "TaskControl Pro"
                content.body = "Es hora de consultar tus actividades y recordatorios."
                content.sound = .default
                // UTC components preserve the absolute Colombia reminder time even while travelling.
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(secondsFromGMT: 0)!
                var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
                components.timeZone = calendar.timeZone
                let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
                requests.append(UNNotificationRequest(identifier: String(n), content: content, trigger: trigger))
            }
            addRequests(requests, index: 0, replyID: id)
        default: reply(id, error: "Operación no disponible.")
        }
    }

    private func addRequests(_ requests: [UNNotificationRequest], index: Int, replyID: String) {
        guard index < requests.count else { reply(replyID); return }
        center.add(requests[index]) { [weak self] error in
            guard let self = self else { return }
            if let error = error { self.reply(replyID, error: error.localizedDescription) }
            else { self.addRequests(requests, index: index + 1, replyID: replyID) }
        }
    }
}
