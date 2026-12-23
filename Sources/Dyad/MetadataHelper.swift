import AppKit
import CoreServices
import DyadCore

/// AppleScript is confined to the main thread of a disposable helper process.
/// The recorder never waits for Apple Events on its UI/input run loops.
enum MetadataHelper {
    static let browserIDs = BrowserSupport.browserIDs
    static let documentIDs = browserIDs + ["com.apple.finder", "com.apple.Preview"]
    static func run() {
        let audio = AudioSnapshot()
        let audioActivity = AudioActivitySnapshot(ignoredInputPID: getppid(), ignoredInputBundleID: Bundle.main.bundleIdentifier)
        let outputQueue = DispatchQueue(label: "Dyad.metadata-output")
        func emit(_ output: [String: Any]) {
            guard let encoded = TelemetryJSON.encode(output) else { return }
            outputQueue.sync { FileHandle.standardOutput.write(Data((encoded + "\n").utf8)) }
        }
        let permissions = BoundedMetadataCheck()
        var scripts: [String: NSAppleScript] = [:]
        var retryAfter: [String: Date] = [:]
        var lastErrors: [String: Any] = [:]
        func process(_ line: String) {
            autoreleasepool {
                guard let data = line.data(using: .utf8), let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                if let allowed = request["listening_allowed"] as? Bool {
                    audio.setEnabled(allowed, onSample: emit)
                    audioActivity.setEnabled(allowed, onSample: emit)
                }
                if request["control_only"] as? Bool == true { return }
                var output: [String: Any] = [:]
                var permissionMS: [String: Double] = [:]
                var scriptMS: [String: Double] = [:]
                func permission(_ bundle: String, ask: Bool) -> OSStatus? {
                    let started = ProcessInfo.processInfo.systemUptime
                    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { return OSStatus(procNotFound) }
                    let pid = app.processIdentifier
                    let key = bundle + ":\(pid)" + (ask ? ":prompt" : ":check")
                    let result = permissions.resolve(key, timeout: ask ? 15 : 0.5) {
                        let target = NSAppleEventDescriptor(processIdentifier: pid)
                        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
                    }
                    permissionMS[bundle] = (ProcessInfo.processInfo.systemUptime - started) * 1000
                    return result
                }
                let requestPermission = request["request_permissions"] as? Bool == true
                if requestPermission, let targets = request["permission_targets"] as? [String] {
                    // The Retry menu action asks for every running supported app, not only the
                    // frontmost one, so Safari/Spotify/etc. are covered wherever focus is.
                    var requested: [String: Any] = [:]
                    for bundle in targets {
                        if let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.processIdentifier {
                            permissions.invalidate(bundle + ":\(pid):prompt")
                            permissions.invalidate(bundle + ":\(pid):check")
                        }
                        let status = permission(bundle, ask: true)
                        requested[bundle] = status.map { $0 as Any } ?? "permission_check_timed_out"
                        if status == noErr {
                            for identity in ["document:" + bundle, bundle == "com.spotify.client" ? "spotify" : ""] where !identity.isEmpty {
                                retryAfter[identity] = nil
                            }
                        }
                    }
                    output["permission_requests"] = requested
                }
                func execute(_ key: String, _ source: String, bundle: String, cacheKey: String? = nil) -> NSAppleEventDescriptor? {
                    let identity = cacheKey ?? key
                    if !requestPermission, let retry = retryAfter[identity], Date() < retry {
                        output[key + "_error"] = lastErrors[identity] ?? -1
                        output[key + "_retry_after_ms"] = Int64(retry.timeIntervalSince1970 * 1000)
                        return nil
                    }
                    // Sending an Apple Event can itself prompt. Preflight without asking
                    // unless this sample came from the user's explicit Retry menu action.
                    guard let permission = permission(bundle, ask: requestPermission) else {
                        output[key + "_error"] = MetadataPolicy.appleEventTimeout
                        output[key + "_status"] = "permission_check_timed_out"
                        retryAfter[identity] = Date().addingTimeInterval(30)
                        lastErrors[identity] = MetadataPolicy.appleEventTimeout
                        return nil
                    }
                    guard permission == noErr else {
                        output[key + "_error"] = permission
                        output[key + "_status"] = "automation_permission_unavailable"
                        retryAfter[identity] = Date().addingTimeInterval(30)
                        lastErrors[identity] = permission
                        return nil
                    }
                    var error: NSDictionary?
                    let started = ProcessInfo.processInfo.systemUptime
                    let result: NSAppleEventDescriptor? = DispatchQueue.main.sync {
                        autoreleasepool {
                            if scripts[identity] == nil { scripts[identity] = NSAppleScript(source: "with timeout of 2 seconds\n\(source)\nend timeout") }
                            return scripts[identity]?.executeAndReturnError(&error)
                        }
                    }
                    scriptMS[bundle] = (ProcessInfo.processInfo.systemUptime - started) * 1000
                    if let error {
                        output[key + "_error"] = error[NSAppleScript.errorNumber] ?? -1
                        // A -1712 timeout backs off only briefly; other errors keep the 30 s back-off.
                        let delay = MetadataPolicy.retryDelay(afterError: (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue)
                        retryAfter[identity] = Date().addingTimeInterval(delay)
                        lastErrors[identity] = error[NSAppleScript.errorNumber] ?? -1
                        return nil
                    }
                    return result
                }
                if let bundle = request["bundle_id"] as? String, documentIDs.contains(bundle) {
                    let expression: String
                    if bundle == "com.apple.finder" {
                        expression = "if (count of Finder windows) > 0 then\nreturn POSIX path of (target of front Finder window as alias)\nelse\nreturn POSIX path of (desktop as alias)\nend if"
                    } else if bundle == "com.apple.Preview" { expression = "return path of front document" }
                    else if bundle == "com.apple.Safari" || bundle == "org.webkit.nightly.WebKit" { expression = "return URL of front document" }
                    else { expression = "return URL of active tab of front window" }
                    if let result = execute("document", "tell application id \"\(bundle)\"\n\(expression)\nend tell", bundle: bundle, cacheKey: "document:" + bundle) {
                        output["url"] = result.stringValue ?? ""
                        output["url_source"] = MetadataPolicy.sourceAppleScript
                        output["document_status"] = "ok"
                    }
                } else { output["document_status"] = "not_applicable" }
                if request["sample_spotify"] as? Bool == true {
                    if request["spotify_running"] as? Bool == true,
                       let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").first {
                        let started = ProcessInfo.processInfo.systemUptime
                        do {
                            output["spotify"] = try SpotifySnapshot.read(pid: app.processIdentifier)
                            output["spotify_status"] = "ok"
                        } catch let error as SpotifySnapshot.Failure {
                            output["spotify_error"] = error.code
                            output["spotify_status"] = error.code == errAEEventWouldRequireUserConsent ? "automation_consent_required" : (error.code == errAEEventNotPermitted ? "automation_permission_denied" : "apple_event_failed")
                        } catch {
                            output["spotify_error"] = -1
                            output["spotify_status"] = "apple_event_failed"
                        }
                        output["spotify_query_ms"] = (ProcessInfo.processInfo.systemUptime - started) * 1000
                    } else { output["spotify"] = ["state": "not_running"] }
                }
                output["permission_check_ms"] = permissionMS
                output["applescript_ms"] = scriptMS
                emit(output)
            }
        }
        // Keep the main run loop available for Apple Events and notifications.
        // Permission checks must not block main (they may need its run loop).
        // Only NSAppleScript creation/execution is dispatched to main.
        DispatchQueue.global(qos: .utility).async {
            while let line = readLine() {
                process(line)
            }
            DispatchQueue.main.async { exit(0) }
        }
        RunLoop.main.run()
    }
}
