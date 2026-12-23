import Foundation

/// Browser bundle IDs whose URL is sampled. Chromium browsers share the
/// `URL of active tab of front window` dictionary and expose the tab URL as the
/// window's AXDocument, which identifies the actual focused window.
public enum BrowserSupport {
    public static let webKitIDs = ["com.apple.Safari", "org.webkit.nightly.WebKit"]
    public static let chromiumIDs = ["com.google.Chrome", "com.google.Chrome.canary", "org.chromium.Chromium",
                                     "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser",
                                     "com.operasoftware.OperaGX"]
    public static var browserIDs: [String] { webKitIDs + chromiumIDs }
    public static func isChromium(_ bundleID: String) -> Bool { chromiumIDs.contains(bundleID) }
}

public enum MetadataPolicy {
    /// errAETimeout. One slow Apple Event response should not blank URLs for long.
    public static let appleEventTimeout = -1712
    public static let timeoutRetryDelay: TimeInterval = 3
    public static let errorRetryDelay: TimeInterval = 30
    public static func retryDelay(afterError code: Int?) -> TimeInterval {
        code == appleEventTimeout ? timeoutRetryDelay : errorRetryDelay
    }
    public static let sourceAppleScript = "applescript"
    public static let sourceAXDocument = "ax_document"

    /// Prefer Chromium's focused-window AXDocument. Its AppleScript front window can
    /// differ (for example, an automation-created window). Keep errors and disagreement
    /// flags so the distinction stays auditable, without logging a second window's URL.
    public static func applyURLFallback(_ fields: inout [String: Any], bundleID: String, axDocument: String?) {
        guard BrowserSupport.isChromium(bundleID),
              let axDocument, !axDocument.isEmpty else { return }
        let scriptURL = fields["url"] as? String
        if let scriptURL, scriptURL != axDocument { fields["document_source_mismatch"] = true }
        fields["url"] = axDocument
        fields["url_source"] = sourceAXDocument
        fields["document_status"] = scriptURL == nil ? "ax_document_fallback" : "ok"
    }
}

public enum WindowPolicy {
    /// Fast recovery for document providers and apps missing AX notifications;
    /// fully observed apps use native events plus the slower reconciliation tick.
    public static func needsFrequentReconciliation(documentPolling: Bool, accessibility: String) -> Bool {
        documentPolling || (accessibility != "observed" && accessibility != "permission_denied")
    }
    /// Quick Look panels, AXUnknown elements, sheets and dialogs are not standard windows;
    /// for those the app's main window title is recorded separately.
    public static func isStandard(role: String?, subrole: String?) -> Bool {
        role == "AXWindow" && subrole == "AXStandardWindow"
    }
    public static let titleRetryDelay: TimeInterval = 0.5
}

/// Allows one delayed re-read per failure episode: a missing/empty title schedules a
/// retry once for a given window key; a successful non-empty title re-arms it.
public struct TitleRetryGate {
    private var retriedKey: String?
    public init() {}
    public mutating func shouldRetry(title: String?, key: String) -> Bool {
        if let title, !title.isEmpty { retriedKey = nil; return false }
        guard retriedKey != key else { return false }
        retriedKey = key
        return true
    }
}

public enum InputPolicy {
    /// Secure Input pauses all input capture: key codes, modifier changes, mouse movement and
    /// clicks. App/window/title/URL collection is not gated by it.
    public static func mayRecord(isKey: Bool, secureInput: Bool) -> Bool { !secureInput }
}
