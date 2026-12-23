import AppKit
import CoreServices
import DyadCore

/// Finite, read-only diagnostics; never prompts, launches Spotify, or changes playback.
enum SpotifyDiagnostics {
    static func run() {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").first else {
            print("{\"status\":\"not_running\"}"); return
        }
        let pid = app.processIdentifier
        let checks = BoundedMetadataCheck()
        var rows: [[String: Any]] = []
        for variant in ["bundle_wildcard", "pid_wildcard", "pid_get"] {
            let start = ProcessInfo.processInfo.systemUptime
            let result = checks.resolve(variant, timeout: 0.75) {
                let target = variant == "bundle_wildcard" ? NSAppleEventDescriptor(bundleIdentifier: "com.spotify.client") : NSAppleEventDescriptor(processIdentifier: pid)
                return AEDeterminePermissionToAutomateTarget(target.aeDesc,
                    variant == "pid_get" ? AEEventClass(kAECoreSuite) : typeWildCard,
                    variant == "pid_get" ? AEEventID(kAEGetData) : typeWildCard, false)
            }
            rows.append(["test": variant, "status": result.map { $0 as Any } ?? "timeout", "elapsed_ms": (ProcessInfo.processInfo.systemUptime - start) * 1000])
        }
        for variant in ["direct_pid", "direct_bundle"] {
            let target = variant == "direct_pid" ? NSAppleEventDescriptor(processIdentifier: pid) : NSAppleEventDescriptor(bundleIdentifier: "com.spotify.client")
            let spec = NSAppleEventDescriptor.record()
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
            spec.setDescriptor(NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyAEContainer))
            spec.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
            spec.setDescriptor(NSAppleEventDescriptor(typeCode: 0x70506c53), forKeyword: AEKeyword(keyAEKeyData)) // pPlS
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(spec.coerce(toDescriptorType: DescType(typeObjectSpecifier))!, forKeyword: AEKeyword(keyDirectObject))
            var reply = AppleEvent()
            let start = ProcessInfo.processInfo.systemUptime
            let status = AESendMessage(event.aeDesc, &reply, AESendMode(kAEWaitReply | kAENeverInteract | kAEDoNotPromptForUserConsent), 120)
            let result = NSAppleEventDescriptor(aeDescNoCopy: &reply)
            rows.append(["test": variant, "status": status, "reply_error": result.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value as Any? ?? NSNull(), "has_result": result.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) != nil, "elapsed_ms": (ProcessInfo.processInfo.systemUptime - start) * 1000])
        }
        if let encoded = TelemetryJSON.encode(["tests": rows]) { print(encoded) }
    }
}
