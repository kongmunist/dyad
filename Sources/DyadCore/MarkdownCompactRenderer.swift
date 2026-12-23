import AppKit
import Foundation

/// Compact, zero-dependency Markdown -> `NSAttributedString` renderer tuned for dense
/// Midnight-Slate popover display (11.5pt base body, tight vertical spacing).
/// Supports headings (`#`/`##`/`###`), `**bold**`, `*italic*`, `` `inline code` ``,
/// fenced code blocks (```), bullet & numbered lists, `[links](url)`, and `> ` blockquotes.
public enum MarkdownCompactRenderer {
    public struct Palette {
        public let textPrimary: NSColor
        public let textHeading: NSColor
        public let textMuted: NSColor
        public let inlineCodeText: NSColor
        public let inlineCodeBackground: NSColor
        public let codeBlockText: NSColor
        public let codeBlockBackground: NSColor
        public let linkColor: NSColor
        public let quoteAccent: NSColor

        public static let midnightSlate = Palette(
            textPrimary: NSColor(srgbRed: 0.918, green: 0.941, blue: 0.973, alpha: 1.0),
            textHeading: NSColor(srgbRed: 0.980, green: 0.988, blue: 1.000, alpha: 1.0),
            textMuted: NSColor(srgbRed: 0.600, green: 0.675, blue: 0.785, alpha: 1.0),
            inlineCodeText: NSColor(srgbRed: 0.600, green: 0.816, blue: 0.996, alpha: 1.0),
            inlineCodeBackground: NSColor(srgbRed: 0.125, green: 0.165, blue: 0.255, alpha: 0.95),
            codeBlockText: NSColor(srgbRed: 0.808, green: 0.867, blue: 0.949, alpha: 1.0),
            codeBlockBackground: NSColor(srgbRed: 0.088, green: 0.114, blue: 0.176, alpha: 0.98),
            linkColor: NSColor(srgbRed: 0.420, green: 0.678, blue: 0.996, alpha: 1.0),
            quoteAccent: NSColor(srgbRed: 0.460, green: 0.565, blue: 0.780, alpha: 0.85)
        )
    }

    public static let baseFontSize: CGFloat = 11.5

    /// Render raw plain text at the exact same compact density as Markdown mode.
    public static func renderRaw(_ markdown: String, palette: Palette = .midnightSlate) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2.2
        return NSAttributedString(
            string: markdown,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: baseFontSize, weight: .regular),
                .foregroundColor: palette.textPrimary,
                .paragraphStyle: para,
            ]
        )
    }

    /// Render Markdown into a dense, crisp `NSAttributedString`.
    public static func render(_ markdown: String, palette: Palette = .midnightSlate) -> NSAttributedString {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let output = NSMutableAttributedString()

        var inCodeFence = false
        var codeLines: [String] = []
        var isFirstBlock = true

        func appendBlock(_ block: NSAttributedString) {
            if !isFirstBlock && output.length > 0 {
                output.append(NSAttributedString(string: "\n"))
            }
            output.append(block)
            isFirstBlock = false
        }

        func flushCodeBlock() {
            let joined = codeLines.joined(separator: "\n")
            codeLines.removeAll()
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 1.6
            para.firstLineHeadIndent = 7
            para.headIndent = 7
            para.tailIndent = -6
            para.paragraphSpacingBefore = 2.5
            para.paragraphSpacing = 3.0
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
                .foregroundColor: palette.codeBlockText,
                .backgroundColor: palette.codeBlockBackground,
                .paragraphStyle: para,
            ]
            appendBlock(NSAttributedString(string: joined.isEmpty ? " " : joined, attributes: attrs))
        }

        var idx = 0
        while idx < lines.count {
            let rawLine = lines[idx]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            // Fenced code block delimiter (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if inCodeFence {
                    inCodeFence = false
                    flushCodeBlock()
                } else {
                    inCodeFence = true
                    codeLines.removeAll()
                }
                idx += 1
                continue
            }

            if inCodeFence {
                codeLines.append(rawLine)
                idx += 1
                continue
            }

            // Skip redundant blank lines cleanly (keep compact density)
            if trimmed.isEmpty {
                idx += 1
                continue
            }

            // Horizontal rule (`---`, `***`, `___`)
            if trimmed.count >= 3 && (trimmed.allSatisfy({ $0 == "-" }) || trimmed.allSatisfy({ $0 == "*" }) || trimmed.allSatisfy({ $0 == "_" })) {
                let para = NSMutableParagraphStyle()
                para.paragraphSpacingBefore = 2
                para.paragraphSpacing = 2
                appendBlock(NSAttributedString(
                    string: "────────────────────────",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 9.0, weight: .regular),
                        .foregroundColor: palette.textMuted.withAlphaComponent(0.45),
                        .paragraphStyle: para,
                    ]
                ))
                idx += 1
                continue
            }

            // Headings (`# `, `## `, `### `)
            if let heading = parseHeading(trimmed) {
                let size: CGFloat = heading.level == 1 ? 13.0 : (heading.level == 2 ? 12.2 : 11.8)
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 1.8
                para.paragraphSpacingBefore = isFirstBlock ? 0 : 4.5
                para.paragraphSpacing = 2.0
                let baseFont = NSFont.systemFont(ofSize: size, weight: .semibold)
                let rendered = renderInline(
                    heading.text,
                    baseFont: baseFont,
                    baseColor: palette.textHeading,
                    paragraphStyle: para,
                    palette: palette
                )
                appendBlock(rendered)
                idx += 1
                continue
            }

            // Blockquote (`> `)
            if trimmed.hasPrefix(">") {
                var content = String(trimmed.dropFirst())
                if content.hasPrefix(" ") { content.removeFirst() }
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 2.0
                para.firstLineHeadIndent = 4
                para.headIndent = 14
                para.paragraphSpacing = 2.0
                let block = NSMutableAttributedString(
                    string: "▎ ",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: baseFontSize, weight: .bold),
                        .foregroundColor: palette.quoteAccent,
                        .paragraphStyle: para,
                    ]
                )
                let italicBase = NSFontManager.shared.convert(
                    NSFont.systemFont(ofSize: baseFontSize, weight: .regular),
                    toHaveTrait: .italicFontMask
                )
                block.append(renderInline(
                    content,
                    baseFont: italicBase,
                    baseColor: palette.textMuted,
                    paragraphStyle: para,
                    palette: palette
                ))
                appendBlock(block)
                idx += 1
                continue
            }

            // Bullet list (`- `, `* `, `• `)
            if let bullet = parseBulletItem(rawLine) {
                let indent = CGFloat(min(bullet.indentLevel, 3)) * 12.0
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 2.0
                para.firstLineHeadIndent = 4 + indent
                para.headIndent = 15 + indent
                para.paragraphSpacing = 1.5
                let block = NSMutableAttributedString(
                    string: "• ",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: baseFontSize, weight: .bold),
                        .foregroundColor: palette.linkColor,
                        .paragraphStyle: para,
                    ]
                )
                block.append(renderInline(
                    bullet.text,
                    baseFont: NSFont.systemFont(ofSize: baseFontSize, weight: .regular),
                    baseColor: palette.textPrimary,
                    paragraphStyle: para,
                    palette: palette
                ))
                appendBlock(block)
                idx += 1
                continue
            }

            // Numbered list (`1. `, `2. `)
            if let numbered = parseNumberedItem(rawLine) {
                let indent = CGFloat(min(numbered.indentLevel, 3)) * 12.0
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 2.0
                para.firstLineHeadIndent = 4 + indent
                para.headIndent = 20 + indent
                para.paragraphSpacing = 1.5
                let block = NSMutableAttributedString(
                    string: "\(numbered.prefix) ",
                    attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: baseFontSize, weight: .semibold),
                        .foregroundColor: palette.textMuted,
                        .paragraphStyle: para,
                    ]
                )
                block.append(renderInline(
                    numbered.text,
                    baseFont: NSFont.systemFont(ofSize: baseFontSize, weight: .regular),
                    baseColor: palette.textPrimary,
                    paragraphStyle: para,
                    palette: palette
                ))
                appendBlock(block)
                idx += 1
                continue
            }

            // Normal paragraph line
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 2.2
            para.paragraphSpacing = 3.0
            let rendered = renderInline(
                rawLine.trimmingCharacters(in: .whitespaces),
                baseFont: NSFont.systemFont(ofSize: baseFontSize, weight: .regular),
                baseColor: palette.textPrimary,
                paragraphStyle: para,
                palette: palette
            )
            appendBlock(rendered)
            idx += 1
        }

        // Unclosed fence fallback: flush remaining code lines gracefully
        if inCodeFence && !codeLines.isEmpty {
            flushCodeBlock()
        }

        return output
    }

    // MARK: - Block Parsers

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var hashes = 0
        for ch in trimmed {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (hashes, text)
    }

    private static func parseBulletItem(_ raw: String) -> (indentLevel: Int, text: String)? {
        let leadingSpaces = raw.prefix(while: { $0 == " " || $0 == "\t" })
        let spacesCount = leadingSpaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        let rest = raw.dropFirst(leadingSpaces.count)
        guard rest.count >= 2 else { return nil }
        let first = rest.first!
        let second = rest[rest.index(after: rest.startIndex)]
        guard (first == "-" || first == "*" || first == "•") && second == " " else { return nil }
        let text = rest.dropFirst(2).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (spacesCount / 2, text)
    }

    private static func parseNumberedItem(_ raw: String) -> (indentLevel: Int, prefix: String, text: String)? {
        let leadingSpaces = raw.prefix(while: { $0 == " " || $0 == "\t" })
        let spacesCount = leadingSpaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        let rest = String(raw.dropFirst(leadingSpaces.count))
        var digits = ""
        var i = rest.startIndex
        while i < rest.endIndex && rest[i].isNumber && digits.count < 3 {
            digits.append(rest[i])
            i = rest.index(after: i)
        }
        guard !digits.isEmpty, i < rest.endIndex, rest[i] == "." else { return nil }
        let afterDot = rest.index(after: i)
        guard afterDot < rest.endIndex, rest[afterDot] == " " else { return nil }
        let text = String(rest[rest.index(after: afterDot)...]).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : (spacesCount / 2, "\(digits).", text)
    }

    // MARK: - Inline Parser

    private static func renderInline(
        _ input: String,
        baseFont: NSFont,
        baseColor: NSColor,
        paragraphStyle: NSParagraphStyle,
        palette: Palette
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: baseColor,
            .paragraphStyle: paragraphStyle,
        ]
        let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        let monoFont = NSFont.monospacedSystemFont(ofSize: max(10.0, baseFont.pointSize - 0.5), weight: .regular)

        var idx = input.startIndex
        var plainStart = idx

        func flushPlain(upTo end: String.Index) {
            if plainStart < end {
                out.append(NSAttributedString(string: String(input[plainStart..<end]), attributes: baseAttrs))
            }
        }

        while idx < input.endIndex {
            let ch = input[idx]

            // 1. Inline code: `code`
            if ch == "`" {
                let afterOpen = input.index(after: idx)
                if let close = input[afterOpen...].firstIndex(of: "`"), close > afterOpen {
                    flushPlain(upTo: idx)
                    let codeText = String(input[afterOpen..<close])
                    out.append(NSAttributedString(
                        string: " \(codeText) ",
                        attributes: [
                            .font: monoFont,
                            .foregroundColor: palette.inlineCodeText,
                            .backgroundColor: palette.inlineCodeBackground,
                            .paragraphStyle: paragraphStyle,
                        ]
                    ))
                    idx = input.index(after: close)
                    plainStart = idx
                    continue
                }
            }

            // 2. Link: [label](url)
            if ch == "[" {
                let afterOpen = input.index(after: idx)
                if let closeBracket = input[afterOpen...].firstIndex(of: "]") {
                    let nextIdx = input.index(after: closeBracket)
                    if nextIdx < input.endIndex, input[nextIdx] == "(" {
                        let urlStart = input.index(after: nextIdx)
                        if let closeParen = input[urlStart...].firstIndex(of: ")") {
                            let label = String(input[afterOpen..<closeBracket])
                            let rawURL = String(input[urlStart..<closeParen]).trimmingCharacters(in: .whitespaces)
                            if !label.isEmpty, let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(),
                               ["http", "https", "mailto", "file"].contains(scheme) {
                                flushPlain(upTo: idx)
                                out.append(NSAttributedString(
                                    string: label,
                                    attributes: [
                                        .font: baseFont,
                                        .foregroundColor: palette.linkColor,
                                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                                        .link: url,
                                        .paragraphStyle: paragraphStyle,
                                    ]
                                ))
                                idx = input.index(after: closeParen)
                                plainStart = idx
                                continue
                            }
                        }
                    }
                }
            }

            // 3. Bold: **text** or __text__
            if (ch == "*" || ch == "_") {
                let nextIdx = input.index(after: idx)
                if nextIdx < input.endIndex && input[nextIdx] == ch {
                    let delim = ch == "*" ? "**" : "__"
                    let contentStart = input.index(after: nextIdx)
                    if contentStart < input.endIndex,
                       let closeRange = input[contentStart...].range(of: delim),
                       closeRange.lowerBound > contentStart {
                        flushPlain(upTo: idx)
                        let inner = String(input[contentStart..<closeRange.lowerBound])
                        out.append(NSAttributedString(
                            string: inner,
                            attributes: [
                                .font: boldFont,
                                .foregroundColor: palette.textHeading,
                                .paragraphStyle: paragraphStyle,
                            ]
                        ))
                        idx = closeRange.upperBound
                        plainStart = idx
                        continue
                    }
                }
            }

            // 4. Italic: *text* or _text_ (avoid snake_case underscores inside words)
            if ch == "*" || ch == "_" {
                let prevIsWord: Bool = idx > input.startIndex && {
                    let prev = input[input.index(before: idx)]
                    return prev.isLetter || prev.isNumber
                }()
                let afterOpen = input.index(after: idx)
                let nextIsSpace = afterOpen >= input.endIndex || input[afterOpen].isWhitespace
                if !(ch == "_" && prevIsWord) && !nextIsSpace,
                   let close = input[afterOpen...].firstIndex(of: ch),
                   close > afterOpen {
                    let afterClose = input.index(after: close)
                    let trailingIsWord = afterClose < input.endIndex && (input[afterClose].isLetter || input[afterClose].isNumber)
                    if !(ch == "_" && trailingIsWord) {
                        flushPlain(upTo: idx)
                        let inner = String(input[afterOpen..<close])
                        out.append(NSAttributedString(
                            string: inner,
                            attributes: [
                                .font: italicFont,
                                .foregroundColor: baseColor,
                                .paragraphStyle: paragraphStyle,
                            ]
                        ))
                        idx = afterClose
                        plainStart = idx
                        continue
                    }
                }
            }

            idx = input.index(after: idx)
        }

        flushPlain(upTo: input.endIndex)
        return out
    }
}
