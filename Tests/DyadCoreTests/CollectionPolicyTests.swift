import XCTest
@testable import DyadCore

final class CollectionPolicyTests: XCTestCase {
    func testNotificationRecoveryKeepsFastChecksForDocumentsAndBrokenProviders() {
        XCTAssertFalse(WindowPolicy.needsFrequentReconciliation(documentPolling: false, accessibility: "observed"))
        XCTAssertFalse(WindowPolicy.needsFrequentReconciliation(documentPolling: false, accessibility: "permission_denied"))
        XCTAssertTrue(WindowPolicy.needsFrequentReconciliation(documentPolling: true, accessibility: "observed"))
        XCTAssertTrue(WindowPolicy.needsFrequentReconciliation(documentPolling: false, accessibility: "partial_notifications:-25205"))
        XCTAssertTrue(WindowPolicy.needsFrequentReconciliation(documentPolling: false, accessibility: "metadata_error:-25204"))
    }

    func testEveryChromiumBrowserFallsBackToAXDocumentAndRecordsSource() {
        for bundle in BrowserSupport.chromiumIDs {
            var fields: [String: Any] = ["document_error": -1712, "document_retry_after_ms": 1]
            MetadataPolicy.applyURLFallback(&fields, bundleID: bundle, axDocument: "https://example.com/a")
            XCTAssertEqual(fields["url"] as? String, "https://example.com/a", bundle)
            XCTAssertEqual(fields["url_source"] as? String, "ax_document", bundle)
            XCTAssertEqual(fields["document_error"] as? Int, -1712, "AppleScript failure stays auditable")
        }
        XCTAssertTrue(BrowserSupport.isChromium("com.operasoftware.OperaGX"))
        XCTAssertTrue(BrowserSupport.browserIDs.contains("com.apple.Safari"))
    }
    func testFocusedChromiumWindowWinsOverDifferentAppleScriptFrontWindow() {
        var ok: [String: Any] = ["url": "https://applescript.example", "url_source": "applescript"]
        MetadataPolicy.applyURLFallback(&ok, bundleID: "com.google.Chrome", axDocument: "https://ax.example")
        XCTAssertEqual(ok["url"] as? String, "https://ax.example")
        XCTAssertEqual(ok["url_source"] as? String, "ax_document")
        XCTAssertEqual(ok["document_source_mismatch"] as? Bool, true)
        var matching: [String: Any] = ["url": "https://ax.example"]
        MetadataPolicy.applyURLFallback(&matching, bundleID: "com.google.Chrome", axDocument: "https://ax.example")
        XCTAssertNil(matching["document_source_mismatch"])
    }
    func testFallbackDoesNotApplyOutsideChromiumOrToAnEmptyAXDocument() {
        var safari: [String: Any] = ["document_error": -1744]
        MetadataPolicy.applyURLFallback(&safari, bundleID: "com.apple.Safari", axDocument: "https://ax.example")
        XCTAssertNil(safari["url"])
        var empty: [String: Any] = ["document_error": -1712]
        MetadataPolicy.applyURLFallback(&empty, bundleID: "com.google.Chrome", axDocument: "")
        XCTAssertNil(empty["url"]); XCTAssertNil(empty["url_source"])
        MetadataPolicy.applyURLFallback(&empty, bundleID: "com.google.Chrome", axDocument: nil)
        XCTAssertNil(empty["url"])
    }
    func testTimeoutBackOffIsShortOtherErrorsKeepThirtySeconds() {
        XCTAssertLessThanOrEqual(MetadataPolicy.retryDelay(afterError: -1712), 5)
        XCTAssertEqual(MetadataPolicy.retryDelay(afterError: -1743), 30)
        XCTAssertEqual(MetadataPolicy.retryDelay(afterError: nil), 30)
    }
    func testSecureInputPausesKeystrokesAndMouse() {
        XCTAssertFalse(InputPolicy.mayRecord(isKey: true, secureInput: true))
        XCTAssertFalse(InputPolicy.mayRecord(isKey: false, secureInput: true), "mouse movement and clicks pause too")
        XCTAssertTrue(InputPolicy.mayRecord(isKey: true, secureInput: false))
        XCTAssertTrue(InputPolicy.mayRecord(isKey: false, secureInput: false))
    }
    func testStandardWindowDetection() {
        XCTAssertTrue(WindowPolicy.isStandard(role: "AXWindow", subrole: "AXStandardWindow"))
        XCTAssertFalse(WindowPolicy.isStandard(role: "AXWindow", subrole: "AXDialog"))
        XCTAssertFalse(WindowPolicy.isStandard(role: "AXSheet", subrole: nil))
        XCTAssertFalse(WindowPolicy.isStandard(role: "AXUnknown", subrole: nil))
        XCTAssertFalse(WindowPolicy.isStandard(role: "AXWindow", subrole: "AXQuickLookWindow"))
    }
    func testTitleRetryOncePerFailureEpisode() {
        XCTAssertEqual(WindowPolicy.titleRetryDelay, 0.5)
        var gate = TitleRetryGate()
        XCTAssertTrue(gate.shouldRetry(title: nil, key: "1:5"))
        XCTAssertFalse(gate.shouldRetry(title: "", key: "1:5"), "only one retry for the same window")
        XCTAssertTrue(gate.shouldRetry(title: "", key: "1:6"), "a new window gets its own retry")
        XCTAssertFalse(gate.shouldRetry(title: "Inbox", key: "1:6"))
        XCTAssertTrue(gate.shouldRetry(title: nil, key: "1:6"), "success re-arms the retry")
    }
    func testMainWindowTitleIsSeparateAndOmittedWhenAbsent() throws {
        var context = WindowContext()
        context.title = ""; context.role = "AXWindow"; context.subrole = "AXDialog"
        XCTAssertFalse(try context.json().contains("mainWindowTitle"), "existing context JSON is unchanged")
        context.mainWindowTitle = "Report.pdf"
        let decoded = try JSONSerialization.jsonObject(with: Data(try context.json().utf8)) as? [String: Any]
        XCTAssertEqual(decoded?["mainWindowTitle"] as? String, "Report.pdf")
        XCTAssertEqual(decoded?["title"] as? String, "")
    }
}
