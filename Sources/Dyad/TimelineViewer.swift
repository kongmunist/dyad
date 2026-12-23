import AppKit
import DyadCore
import WebKit

/// The viewer is optional: closing its window tears down both WebKit and the HTTP child.
final class TimelineViewer: NSObject, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    private var process: Process?
    private var window: NSWindow?
    private var webView: WKWebView?
    private var endpoint: URL?
    private var generation = 0
    private var displayObserver: NSObjectProtocol?
    private let directory: URL
    var onOpenSettings: (() -> Void)?
    var onError: ((String) -> Void)?
    init(directory: URL) { self.directory = directory; super.init() }
    func open() {
        if let window {
            window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        guard let resources = Bundle.main.resourceURL else { return }
        writeDisplayLayout()
        displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.writeDisplayLayout() }
        generation += 1
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let storedStart = UserDefaults.standard.string(forKey: "dayStartTime") ?? "07:00"
        let dayStart = storedStart.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) == nil ? "07:00" : storedStart
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.DyadSettings = {dayStart: '\(dayStart)', excludeGameMouse: \(UserDefaults.standard.object(forKey: "excludeGameMouse") as? Bool ?? true)};",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.add(self, name: "settings")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.setValue(false, forKey: "drawsBackground")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1150, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Dyad — Timeline"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 0.067, green: 0.082, blue: 0.122, alpha: 1)
        window.minSize = NSSize(width: 760, height: 540)
        window.isReleasedWhenClosed = false; window.delegate = self
        window.contentView = view; window.center()
        window.setFrameAutosaveName("TimelineViewer")
        self.window = window; webView = view
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        view.loadHTMLString("<body style='margin:0;background:#11151f;color:#b9c6dc;font:15px -apple-system,system-ui;padding:32px'>Opening Dyad timeline…</body>", baseURL: nil)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-B", resources.appendingPathComponent("viewer/server.py").path, "--directory", directory.path,
                           "--port", "0", "--parent-pid", String(getpid()),
                           "--icon-helper", Bundle.main.executableURL!.path]
        child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        do { try child.run(); process = child; openEndpoint(attempt: 0, generation: generation) }
        catch { failed("Timeline could not start. Check that Python 3 is installed.") }
    }
    private func openEndpoint(attempt: Int, generation expected: Int) {
        guard expected == generation, window != nil else { return }
        if let data = try? Data(contentsOf: directory.appendingPathComponent("viewer.json")),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pid = object["pid"] as? Int32, pid == process?.processIdentifier,
           let address = object["url"] as? String, let url = URL(string: address) {
            endpoint = url; webView?.load(URLRequest(url: url)); return
        }
        guard attempt < 30, process?.isRunning == true else {
            failed("Timeline unavailable. Check that Python 3 is installed."); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.openEndpoint(attempt: attempt + 1, generation: expected) }
    }
    private func failed(_ message: String) {
        onError?(message)
        webView?.loadHTMLString("<body style='margin:0;background:#11151f;color:#fda4af;font:15px -apple-system,system-ui;padding:32px'>\(message)</body>", baseURL: nil)
        process?.terminate(); process = nil
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        let allowed = url.absoluteString == "about:blank" ||
            (url.scheme == "http" && url.host == "127.0.0.1" && url.port == endpoint?.port)
        decisionHandler(allowed ? .allow : .cancel)
    }
    func windowWillClose(_ notification: Notification) { stop() }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "settings", let fields = message.body as? [String: Any] else { return }
        if fields["open"] as? Bool == true { onOpenSettings?(); return }
        if let start = fields["dayStart"] as? String,
           start.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) != nil {
            UserDefaults.standard.set(start, forKey: "dayStartTime")
        }
        if let excluded = fields["excludeGameMouse"] as? Bool {
            UserDefaults.standard.set(excluded, forKey: "excludeGameMouse")
        }
    }
    func updateSettings() {
        let values: [String: Any] = ["dayStart": UserDefaults.standard.string(forKey: "dayStartTime") ?? "07:00",
            "excludeGameMouse": UserDefaults.standard.object(forKey: "excludeGameMouse") as? Bool ?? true]
        guard let bytes = try? JSONSerialization.data(withJSONObject: values), let json = String(data: bytes, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("document.dispatchEvent(new CustomEvent('dyad-native-settings', {detail: \(json)}));", completionHandler: nil)
    }
    private func writeDisplayLayout() {
        let mainID = CGMainDisplayID()
        let descriptors: [DisplayDescriptor] = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = CGDirectDisplayID(number.uint32Value)
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let pw = mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id))
            let ph = mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id))
            return DisplayDescriptor(
                id: id,
                name: screen.localizedName,
                builtin: CGDisplayIsBuiltin(id) != 0,
                main: id == mainID,
                vendorID: CGDisplayVendorNumber(id),
                modelID: CGDisplayModelNumber(id),
                x: Int(bounds.minX.rounded()),
                y: Int(bounds.minY.rounded()),
                width: Int(bounds.width.rounded()),
                height: Int(bounds.height.rounded()),
                pixelWidth: pw,
                pixelHeight: ph,
                scale: Double(screen.backingScaleFactor)
            )
        }
        let layout = DisplayTopology.layoutFileFields(
            from: DisplayTopology.canonicalOrder(descriptors),
            capturedAtMS: Int64(Date().timeIntervalSince1970 * 1000)
        )
        do {
            let runtime = directory.appendingPathComponent("runtime", isDirectory: true)
            try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
            let file = runtime.appendingPathComponent("display-layout.json")
            try JSONSerialization.data(withJSONObject: layout).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { onError?("Display map could not read the current screen layout") }
    }
    func stop() {
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        displayObserver = nil
        generation += 1; webView?.stopLoading(); webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "settings")
        window?.orderOut(nil); window?.contentView = nil; window?.delegate = nil
        window = nil; webView = nil; endpoint = nil
        process?.terminate(); process = nil
    }
}
