import Foundation

public struct TranslationResult: Equatable {
    public let sourceText: String
    public let translatedText: String
    public let detectedLanguage: String
    public let targetLanguage: String

    public init(sourceText: String, translatedText: String, detectedLanguage: String, targetLanguage: String) {
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.detectedLanguage = detectedLanguage
        self.targetLanguage = targetLanguage
    }

    public var languageBadge: String {
        "\(GoogleTranslateParser.displayLanguage(detectedLanguage)) → \(GoogleTranslateParser.displayLanguage(targetLanguage))"
    }
}

/// Pure parser & URL builder for the Google Translate `gtx` single endpoint.
public enum GoogleTranslateParser {
    public static func buildURL(text: String, source: String = "auto", target: String = "en") -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var comps = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        comps?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: source),
            URLQueryItem(name: "tl", value: target),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: String(trimmed.prefix(4000))),
        ]
        return comps?.url
    }

    /// Parse the JSON array returned by `translate_a/single?client=gtx&dt=t`.
    public static func parse(data: Data, sourceText: String, targetLanguage: String = "en") -> TranslationResult? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              !root.isEmpty,
              let segments = root[0] as? [Any] else {
            return nil
        }

        var parts: [String] = []
        parts.reserveCapacity(segments.count)
        for seg in segments {
            if let pair = seg as? [Any], let translated = pair.first as? String, !translated.isEmpty {
                parts.append(translated)
            }
        }
        let combined = parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combined.isEmpty else { return nil }

        var detected = "auto"
        if root.count > 2, let lang = root[2] as? String, !lang.isEmpty {
            detected = lang
        }
        return TranslationResult(
            sourceText: sourceText.trimmingCharacters(in: .whitespacesAndNewlines),
            translatedText: combined,
            detectedLanguage: detected,
            targetLanguage: targetLanguage
        )
    }

    public static func isEnglish(_ code: String) -> Bool {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "en" || lower.hasPrefix("en-")
    }

    public static func alternateTarget(currentTarget: String) -> String {
        isEnglish(currentTarget) ? "zh-CN" : "en"
    }

    public static func displayLanguage(_ code: String) -> String {
        let lower = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "zh", "zh-cn", "zh-hans": return "ZH"
        case "zh-tw", "zh-hant": return "ZH-TW"
        case "en", "en-us", "en-gb": return "EN"
        case "ja": return "JA"
        case "ko": return "KO"
        case "es": return "ES"
        case "fr": return "FR"
        case "de": return "DE"
        case "auto", "": return "AUTO"
        default: return lower.uppercased()
        }
    }
}
