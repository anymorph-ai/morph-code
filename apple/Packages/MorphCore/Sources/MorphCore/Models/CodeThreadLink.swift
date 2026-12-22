import Foundation

/// The deep link of a Morph Code thread, `morph://code/thread/<id>`, as Copy Thread Link puts it on the clipboard
/// (`morph-dev://` from a Debug build of the Mac app).
///
/// A link pasted into the composer becomes an `@thread` mention: the link leaves the text and the thread waits
/// above the composer as a chip, the same reference an `@` pick makes. The daemon (`model.ThreadLinkIDs`) does the
/// same for a link that stays in the text of a request, so the agent can read the thread either way.
public enum CodeThreadLink {
    /// One thread link in a text.
    public struct Match: Equatable, Sendable {
        /// Where the link is, from its scheme to the end of the thread id.
        public let range: Range<String.Index>
        public let threadId: String
    }

    /// The link of a thread, as Copy Thread Link gives it.
    public static func link(threadId: String) -> String {
        "morph://code/thread/\(threadId)"
    }

    /// The scheme must start a word, so another scheme that ends in "morph" is not a thread link.
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![a-z0-9+.\-])morph(?:-dev)?://code/thread/([a-z0-9._~\-]+)"#,
        options: [.caseInsensitive]
    )

    /// Fast C/CFString literal case-insensitive search for `://code/thread/` that avoids ICU collation
    /// and stays fast even on bridged `NSString` buffers from `NSTextView` / `UITextView`.
    public static func containsThreadLinkMarker(_ text: String) -> Bool {
        let ns = text as NSString
        guard ns.length >= 21 else { return false }
        return ns.range(of: "://code/thread/", options: [.caseInsensitive, .literal]).location != NSNotFound
    }

    /// The thread links in `text`, in order. A full stop that ends a sentence after a link is not part of its id.
    public static func matches(in text: String) -> [Match] {
        guard containsThreadLinkMarker(text) else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: whole).compactMap { result in
            guard let idRange = Range(result.range(at: 1), in: text),
                  let linkRange = Range(result.range, in: text) else { return nil }
            var id = text[idRange]
            while id.last == "." { id = id.dropLast() }
            guard !id.isEmpty else { return nil }
            return Match(range: linkRange.lowerBound..<id.endIndex, threadId: String(id))
        }
    }

    /// Takes the thread links that just arrived in the composer out of its text and returns them as references.
    ///
    /// A link is lifted when it stands on its own (whitespace or the text's edge on both sides), `resolve` knows
    /// its thread, and `previous` did not already link that thread: a link the member kept as text is not taken
    /// from under a later keystroke. The spaces after a lifted link go with it, so the words around it keep one
    /// space between them. Returns nil when no link is lifted.
    public static func lifting(
        from text: String,
        previous: String,
        resolve: (String) -> CodeContextReference?
    ) -> (text: String, references: [CodeContextReference])? {
        guard containsThreadLinkMarker(text) else { return nil }
        // Fast path for single-character edits on huge drafts that already carry an unresolvable link:
        // locate the edited UTF-8 window and skip full-document regex when the edited neighborhood has no link marker.
        if text.utf8.count > 4_096, !previous.isEmpty {
            let newUTF8 = text.utf8
            let oldUTF8 = previous.utf8
            var nStart = newUTF8.startIndex
            var oStart = oldUTF8.startIndex
            while nStart < newUTF8.endIndex, oStart < oldUTF8.endIndex, newUTF8[nStart] == oldUTF8[oStart] {
                nStart = newUTF8.index(after: nStart)
                oStart = oldUTF8.index(after: oStart)
            }
            var nEnd = newUTF8.endIndex
            var oEnd = oldUTF8.endIndex
            while nEnd > nStart, oEnd > oStart {
                let nPrev = newUTF8.index(before: nEnd)
                let oPrev = oldUTF8.index(before: oEnd)
                if newUTF8[nPrev] != oldUTF8[oPrev] { break }
                nEnd = nPrev
                oEnd = oPrev
            }
            let margin = 128
            let windowStart = newUTF8.index(nStart, offsetBy: -margin, limitedBy: newUTF8.startIndex) ?? newUTF8.startIndex
            let windowEnd = newUTF8.index(nEnd, offsetBy: margin, limitedBy: newUTF8.endIndex) ?? newUTF8.endIndex
            let safeStart = windowStart.samePosition(in: text) ?? text.startIndex
            let safeEnd = windowEnd.samePosition(in: text) ?? text.endIndex
            let editedSlice = String(text[safeStart..<safeEnd])
            guard containsThreadLinkMarker(editedSlice) else { return nil }
        }
        let found = matches(in: text)
        guard !found.isEmpty else { return nil }
        let alreadyLinked = Set(matches(in: previous).map(\.threadId))

        var references: [CodeContextReference] = []
        var kept = ""
        var cursor = text.startIndex
        var lifted = false
        for match in found where !alreadyLinked.contains(match.threadId) && match.range.lowerBound >= cursor {
            let before = match.range.lowerBound > text.startIndex ? text[text.index(before: match.range.lowerBound)] : nil
            let after = match.range.upperBound < text.endIndex ? text[match.range.upperBound] : nil
            guard before?.isWhitespace ?? true, after?.isWhitespace ?? true,
                  let reference = resolve(match.threadId) else { continue }
            if !references.contains(where: { $0.key == reference.key }) {
                references.append(reference)
            }
            var upper = match.range.upperBound
            while upper < text.endIndex, text[upper] == " " || text[upper] == "\t" {
                upper = text.index(after: upper)
            }
            kept += text[cursor..<match.range.lowerBound]
            cursor = upper
            lifted = true
        }
        guard lifted else { return nil }
        kept += text[cursor...]
        return (kept, references)
    }
}
