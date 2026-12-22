import AppKit
import SwiftUI

enum SearchHighlight {
    // Work in character boundaries, then share the same UTF-16 ranges with both renderers.
    static func ranges(_ name: String, terms: [String], fuzzy: Bool) -> [NSRange] {
        var result = [NSRange]()
        for term in terms where !term.isEmpty {
            var start = name.startIndex
            while start < name.endIndex,
                  let match = name.range(of: term, options: .caseInsensitive, range: start..<name.endIndex, locale: .current),
                  !match.isEmpty {
                result.append(NSRange(match, in: name))
                start = match.upperBound
            }
            guard start == name.startIndex, fuzzy, (3...48).contains(term.count) else { continue }
            var partial = [NSRange]()
            for character in term {
                guard let match = name.range(of: String(character), options: .caseInsensitive, range: start..<name.endIndex)
                else { break }
                partial.append(NSRange(match, in: name))
                start = match.upperBound
            }
            if partial.count == term.count { result += partial }
        }
        return result
    }

    static func title(_ name: String, terms: [String], fuzzy: Bool) -> AttributedString {
        var text = AttributedString(name)
        for span in ranges(name, terms: terms, fuzzy: fuzzy) {
            if let range = Range(span, in: text) {
                text[range].backgroundColor = Color.yellow.opacity(0.32)
                text[range].font = .body.bold()
            }
        }
        return text
    }
}

extension NSTextField {
    func showName(_ name: String, query: String, suffix: String = "") {
        guard !query.isEmpty else { stringValue = name + suffix; return }
        let text = NSMutableAttributedString(string: name + suffix)
        for span in SearchHighlight.ranges(name, terms: [query], fuzzy: false) {
            text.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.32), range: span)
            if let font {
                text.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask), range: span)
            }
        }
        attributedStringValue = text
    }
}
