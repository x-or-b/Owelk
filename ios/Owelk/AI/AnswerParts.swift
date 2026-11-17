import Foundation

/// An answer's parts, as the desktop splits them (`noteBlocks` in qml/AiController.qml, `takeChatTitle` and
/// `takeFollowUps` in src/ai/AiService.cpp): the text shown; the chat's name and the questions to ask next, which a
/// finished answer gives at its end and which are kept apart; the notes it proposes (`<note_new title>…</note_new>`,
/// `<note_update id title>…</note_update>`); and its marks for the paper (`<marks>…</marks>`, added on the Mac).
struct AnswerParts: Equatable {
    struct Note: Equatable {
        /// It revises the note with this ID ("" for a new note).
        let id: String
        let title: String
        let body: String
    }

    /// The answer without its blocks.
    var text = ""
    /// The answer with each note's Markdown in place and the marks left out: what is copied.
    var plain = ""
    var notes: [Note] = []
    /// A note or the marks are still being written (the answer is coming in).
    var preparing = false

    private static let notePattern = try! NSRegularExpression(pattern: #"<note_(update|new)\b([^>]*)>([\s\S]*?)</note_\1>"#)
    private static let marksPattern = try! NSRegularExpression(pattern: #"<marks>[\s\S]*?</marks>"#)
    private static let unfinished = try! NSRegularExpression(pattern: #"<note_(update|new)\b|<marks>"#)
    private static let title = try! NSRegularExpression(pattern: #"<chat_title>([\s\S]*?)(</chat_title>|$)"#)
    private static let followUps = try! NSRegularExpression(pattern: #"<followups>([\s\S]*?)(?:</followups>|$)"#)

    /// The parts of an answer, saved or still coming in (its name and follow-ups, not yet taken out, are not shown).
    static func of(_ content: String) -> AnswerParts {
        var content = content
        _ = takeTitle(&content)
        if let start = content.range(of: "<followups>") { content = String(content[..<start.lowerBound]) }
        var parts = AnswerParts()
        var text = content, plain = content
        let whole = NSRange(content.startIndex..., in: content)
        for match in notePattern.matches(in: content, range: whole) {
            let attributes = substring(content, match.range(at: 2))
            let update = substring(content, match.range(at: 1)) == "update"
            parts.notes.append(Note(id: update ? value("id", in: attributes) : "",
                                    title: value("title", in: attributes),
                                    body: substring(content, match.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        text = replacing(notePattern, in: text) { _ in "" }
        plain = replacing(notePattern, in: plain) { body in body.trimmingCharacters(in: .whitespacesAndNewlines) }
        text = replacing(marksPattern, in: text) { _ in "" }
        plain = replacing(marksPattern, in: plain) { _ in "" }
        if let open = unfinished.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(open.range, in: text) {
            parts.preparing = true
            text = String(text[..<range.lowerBound])
            if let cut = unfinished.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)),
               let range = Range(cut.range, in: plain) {
                plain = String(plain[..<range.lowerBound])
            }
        }
        parts.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        parts.plain = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        return parts
    }

    /// The chat's name a first answer gives, taken out of it (an unclosed block at the end, a stopped answer's, is
    /// dropped): 80 characters at most, without wrapping quotes or a final period.
    static func takeTitle(_ answer: inout String) -> String {
        let whole = NSRange(answer.startIndex..., in: answer)
        guard let match = title.firstMatch(in: answer, range: whole), let range = Range(match.range, in: answer),
              !(match.range(at: 2).length == 0 && match.range(at: 1).length > 200) else { return "" }
        let closed = match.range(at: 2).length > 0
        var name = closed ? substring(answer, match.range(at: 1)).split(whereSeparator: \.isWhitespace).joined(separator: " ") : ""
        answer.removeSubrange(range)
        answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrapping = CharacterSet(charactersIn: "\"'\u{201C}\u{2018}\u{201D}\u{2019}*#").union(.whitespaces)
        name = name.trimmingCharacters(in: wrapping)
        while name.hasSuffix(".") { name = String(name.dropLast()).trimmingCharacters(in: wrapping) }
        return String(name.prefix(80))
    }

    /// The questions an answer suggests asking next, taken out of it: up to three, without bullets or numbers.
    static func takeFollowUps(_ answer: inout String) -> [String] {
        let whole = NSRange(answer.startIndex..., in: answer)
        guard let match = followUps.firstMatch(in: answer, range: whole), let range = Range(match.range, in: answer)
        else { return [] }
        let bullet = try! NSRegularExpression(pattern: #"^\s*(?:[-*\u2022]|\d+[.)])\s*"#)
        var questions: [String] = []
        for line in substring(answer, match.range(at: 1)).components(separatedBy: "\n") {
            let question = bullet.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line),
                                                           withTemplate: "").trimmingCharacters(in: .whitespaces)
            if !question.isEmpty, question.count <= 200, questions.count < 3 { questions.append(question) }
        }
        answer.removeSubrange(range)
        answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return questions
    }

    private static func substring(_ text: String, _ range: NSRange) -> String {
        Range(range, in: text).map { String(text[$0]) } ?? ""
    }

    /// An attribute's value (`name="…"`), unescaped as the desktop unescapes it.
    private static func value(_ name: String, in attributes: String) -> String {
        guard let match = try? NSRegularExpression(pattern: "\\b\(name)=\"([^\"]*)\"")
            .firstMatch(in: attributes, range: NSRange(attributes.startIndex..., in: attributes)) else { return "" }
        return substring(attributes, match.range(at: 1)).replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Each match replaced by what `body` makes of its third group (the note's Markdown), or of nothing.
    private static func replacing(_ pattern: NSRegularExpression, in text: String, with body: (String) -> String) -> String {
        var out = text
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: out) else { continue }
            let inner = match.numberOfRanges > 3 ? substring(text, match.range(at: 3)) : ""
            out.replaceSubrange(range, with: body(inner))
        }
        return out
    }
}
