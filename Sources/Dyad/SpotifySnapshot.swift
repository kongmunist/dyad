import AppKit
import CoreServices

/// Read-only, PID-addressed Apple Events. Bundle-ID routing can hang for Spotify
/// even while the running process responds. Never launches Spotify or prompts.
enum SpotifySnapshot {
    struct Failure: Error { let code: OSStatus }
    static func property(_ code: OSType, container: NSAppleEventDescriptor = .null()) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code), forKeyword: AEKeyword(keyAEKeyData))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier))!
    }
    static func read(pid: pid_t) throws -> [String: Any] {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        func get(_ code: OSType, track: Bool = false) throws -> NSAppleEventDescriptor {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw Failure(code: OSStatus(errAETimeout)) }
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData), targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            let container = track ? property(0x7054726b) : .null() // pTrk
            event.setParam(property(code, container: container), forKeyword: AEKeyword(keyDirectObject))
            var reply = AppleEvent()
            let status = AESendMessage(event.aeDesc, &reply,
                AESendMode(kAEWaitReply | kAENeverInteract | kAEDoNotPromptForUserConsent), max(1, Int(remaining * 60)))
            let result = NSAppleEventDescriptor(aeDescNoCopy: &reply)
            guard status == noErr else { throw Failure(code: status) }
            if let error = result.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)), error.int32Value != 0 {
                throw Failure(code: error.int32Value)
            }
            guard let value = result.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { throw Failure(code: OSStatus(errAECoercionFail)) }
            return value
        }
        let stateCode = try get(0x70506c53).enumCodeValue // pPlS
        let states: [OSType: String] = [0x6b505353: "stopped", 0x6b505350: "playing", 0x6b505370: "paused"]
        var music: [String: Any] = ["state": states[stateCode] ?? "unknown"]
        guard music["state"] as? String != "stopped" else { return music }
        for (key, code): (String, OSType) in [("track", 0x706e616d), ("artist", 0x70417274), ("track_id", 0x49442020), ("album", 0x70416c62)] {
            music[key] = try get(code, track: true).stringValue ?? ""
        }
        music["position_s"] = try get(0x70506f73).doubleValue // pPos
        music["duration_s"] = try get(0x70447572, track: true).doubleValue / 1000 // pDur
        music["volume"] = try get(0x70566f6c).int32Value // pVol
        return music
    }
}
