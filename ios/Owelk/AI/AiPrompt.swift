import Foundation
import PDFKit

/// What is asked of the AI about a paper, built as the desktop builds it (`buildAiPrompt` in src/ai/AiContext.cpp):
/// the system prompt with the answer's language and the reader's level, the paper's text (cached by the service, so
/// later questions about the paper cost less), and the request itself.
struct AiPrompt {
    enum Action {
        /// A question about the paper (or the selection with it).
        case ask(String)
        /// Help understanding the selected passage.
        case explain
        /// Key idea, method and limits, in three lines.
        case summary
        /// A reading guide: what the paper is about, the order to read it in, marks for its key passages and a note.
        case guide
    }

    var system: String
    /// The paper (title and text with page markers): the same for every question about it.
    var context: String
    var text: String

    /// The desktop's budget for the paper's text, in characters.
    static let budget = 60000

    /// `nameChat`: a first question in a new chat, which the answer names; `followUps`: the answer ends with
    /// questions to ask next; `webSearch`: the service may search the web (the desktop's `AiMaterials`).
    /// With other papers, `paperText` holds each under a line "=== P2: Title ===" and `markers` names them
    /// ("P1: Title", the chat's own first); `budget` is the room for paper text; `images` are pictures sent along,
    /// named when they come from the paper.
    static func build(_ action: Action, title: String, paperText: String, selection: String = "",
                      pageText: String = "", pageNumber: Int = 0, language: String = AiSettings.language,
                      level: String = AiSettings.level, nameChat: Bool = false, followUps: Bool = false,
                      webSearch: Bool = false, markers: [String] = [], budget: Int = AiPrompt.budget,
                      images: [String] = [], guideMode: String = AiSettings.guideMode) -> AiPrompt {
        let target = languageName(language)
        var system = "You are a research reading assistant inside Owelk, a paper reader. Help the reader understand "
            + "the paper from the material provided. Ground answers in that material; when it does not contain the "
            + "answer, say so and separate general knowledge from what the paper states. Keep technical terms, symbols "
            + "and citations exact. Use concise Markdown. Write math as LaTeX: $...$ inline and $$...$$ on its own line "
            + "for display."
        if case let .ask(question) = action, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            system += " Answer in the language of the reader's request."
        } else if target.isEmpty {
            system += " Answer in the language of the paper."
        } else {
            system += " Answer in \(target); keep technical terms in their original form where that is clearer."
        }
        if level == "brief" {
            system += " Be brief, for a reader who knows the basics of the field: the key point first, then only what "
                + "is needed to follow it; define unfamiliar symbols in a few words and skip examples unless asked."
        } else {
            system += " Write for a student new to this field (an undergraduate or first-year graduate student): plain "
                + "words and short sentences; define each symbol and technical term the first time it appears; give the "
                + "intuition before the formal statement; and add a small concrete example, with simple numbers or an "
                + "everyday analogy, where it helps. Do not assume background the paper does not explain; when you add "
                + "it, say that it is background knowledge."
        }
        // Notes: the answer proposes a whole note in a block shown as a card; the reader applies it.
        let guide = if case .guide = action { true } else { false }
        system += "\n\nThe reader keeps Markdown notes in Owelk. Only when the reader asks you to write a note or to "
            + "change or add to one" + (guide ? " (or for a reading guide: one short new note with the paper's big "
                                        + "picture and the order to read it in)" : "")
            + ", put the whole note after your reply in one block: <note_update id=\"ID\" title=\"Title\">the complete "
            + "revised Markdown</note_update> for a note given above (keep everything they did not ask to change), or "
            + "<note_new title=\"Title\">Markdown</note_new> for a new note. Owelk shows the block to the reader, who "
            + "decides whether to apply it, so do not say it is saved. Never write these blocks otherwise."
        // Marks for the paper (a reading guide): passages quoted exactly, so Owelk can find them on their pages.
        if guide {
            system += "\n\nOwelk can put marks on the paper for the reader. Only when the reader asks you to highlight, "
                + "mark or annotate the paper, or for a reading guide, put after your reply one block:\n<marks>\n<mark "
                + "page=\"N\" kind=\"highlight\" type=\"claim\" quote=\"exact words\">comment</mark>\n</marks>\nwith one "
                + "<mark> per mark. page is the page number marked in the paper's text. kind is how the mark shows; use "
                + "whichever helps the reader (none has to be used): highlight (tints the words; the usual one), comment "
                + "(outlines the words and keeps the comment, for a remark that need not stand out), text (a short label "
                + "in the margin beside the words, at most 6 words such as \"Main result\" or \"Key definition\", written "
                + "as the mark's text; quote says where), or region (outlines a whole figure or table: give "
                + "figure=\"Figure 3\" or figure=\"Table 2\" as the paper labels it instead of quote, and the comment says "
                + "what it shows). quote is one sentence or a clause of it, about 8 to 30 words, copied character for "
                + "character from that page, with no ellipsis and no double quotes in it. type is claim (a main claim or "
                + "contribution), term (a definition or key term), method (how it works) or result (a finding or a "
                + "limitation). The comment, in the language of your answer, is plain text with any math as $...$. "
                + (guideMode == "concise"
                   ? "Be brief: about one mark for every three pages (at least 5, at most 12), only what the paper "
                     + "stands on; each comment is one short sentence."
                   : "Be thorough and kind: about one mark per page (at least 8, at most 30), through every section "
                     + "(introduction, method, experiments, conclusion) and its key figures and tables; each comment "
                     + "says in one to three plain sentences what it means and why it matters, defining its terms, for a "
                     + "student new to the field.")
                + " Keep the marks in page order. Owelk shows the marks to the reader, who decides whether to add them, "
                + "so do not say they are added. Put no page citations inside the block. Never write this block otherwise."
        }
        if nameChat {
            system += "\n\nAfter your answer, name this conversation for the reader's list of chats, on a line of its "
                + "own: <chat_title>name</chat_title>, 2 to 6 words in the language of the question saying what it is "
                + "about (paper and method names as written), with no quotes and no final period."
        }
        if followUps {
            system += "\n\nAfter everything else, end with two or three short questions the reader might ask next about "
                + "this, in the language of your answer, one per line in a single block: <followups>\nquestion\n"
                + "question\n</followups>. Nothing comes after the block."
        }
        if markers.count > 1, !paperText.isEmpty {
            system += " The material holds several papers, each opened by a line such as \"=== P2: Title ===\" ("
                + markers.joined(separator: "; ") + "; a paper whose text is not repeated was sent earlier in the "
                + "conversation). When a statement draws on a paper, cite its place right after it as [P2 p. N: \"exact "
                + "words\"], where P2 is that paper's marker, N is the page number marked in its text and the words are "
                + "a short phrase (about 4 to 12 words) copied exactly from that page. Say which paper each point comes from."
        } else if !paperText.isEmpty || !pageText.isEmpty {
            system += " When a statement draws on the paper, cite its place right after it as [p. N: \"exact words\"], "
                + "where N is the page number marked in the material and the words are a short phrase (about 4 to 12 "
                + "words) copied exactly from that page."
        }
        if webSearch {
            system += "\n\nYou can search the web. Use your judgment: search when it would make the answer better, for "
                + "example for recent work, newer methods, what came after the paper, or facts the material does not "
                + "hold; when the material already answers the question, answer from it. Say which statements come "
                + "from the web, and cite each web source right after the statement as a Markdown link [site or "
                + "title](https://...). Never cite web sources with numbers such as [1] or with page markers."
        }

        var cut = false
        var context: [String] = []
        if !title.isEmpty { context.append("<paper>\nTitle: \(title)\n</paper>") }
        if !paperText.isEmpty { context.append("<paper_text>\n\(clip(paperText, budget, &cut))\n</paper_text>") }
        var parts: [String] = []
        if !selection.isEmpty { parts.append("<selection>\n\(clip(selection, 20000, &cut))\n</selection>") }
        if !pageText.isEmpty, paperText.isEmpty {
            parts.append("<page number=\"\(pageNumber)\">\n\(clip(pageText, 20000, &cut))\n</page>")
        }
        var task: String
        switch action {
        case let .ask(question):
            let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
            task = question.isEmpty ? "Help me understand this material." : question
        case .explain:
            task = "Help me understand the selected passage: what it says, what each symbol and term in it means, and "
                + "why it matters in this paper."
        case .guide:
            task = "Make a reading guide for this paper, for a reader about to read it. In a few short paragraphs: what "
                + "the paper is about and why it matters, the background it assumes, and the order to read it in (which "
                + "sections to read closely and which to skim). Then mark the paper in a <marks> block (highlights, "
                + "comments, margin labels and figure or table regions, as they help) and put the big picture in one "
                + "short <note_new> block, as described above."
        case .summary:
            task = "Summarize the paper for the reader's notes in exactly three Markdown list items, keeping these "
                + "English labels:\n- Key idea: …\n- Method: …\n- Limits: …\nOne sentence each, in "
                + "\(target.isEmpty ? "the paper's language" : target); keep technical terms as the paper writes them. "
                + "No other text."
        }
        let named = images.filter { !$0.isEmpty }
        if !named.isEmpty {
            task += "\n\nAttached from the paper: " + named.joined(separator: "; ") + "."
        } else if !images.isEmpty {
            task += "\n\nAn image is attached."
        }
        if cut { task += "\n\n(Some material was shortened to fit; mention it if the answer depends on the missing part.)" }
        parts.append(task)
        return AiPrompt(system: system, context: context.joined(separator: "\n\n"), text: parts.joined(separator: "\n\n"))
    }

    /// The room for paper text, as the desktop's `paperRoom`: what the service's models read at once (in characters,
    /// about three to a token), less the conversation sent with it, never below a floor.
    static func room(for service: AiService, conversation: Int) -> Int {
        let window = service == .claude ? 1_800_000 : service == .openai ? 600_000 : budget
        return max(min(20000, window / 2), window - conversation)
    }

    /// Page citations made links to their papers' places, as the desktop's `withPageLinks` stores them:
    /// [p. 3: "words"] or [P2 p. 3: "words"] (several may share the brackets) becomes
    /// [P2 p. 3](owelk://document/<id>#page=3&q=words); `documents` are the papers' IDs, P1 first.
    static func withPageLinks(_ answer: String, documents: [String]) -> String {
        let brackets = try! NSRegularExpression(pattern: #"\[((?:P\d{1,2}[\s,]*)?pp?\.\s*\d[^\]]*)\](?!\()"#)
        let cite = try! NSRegularExpression(pattern: #"(?:P(\d{1,2})[\s,]*)?pp?\.\s*(\d{1,4})(?:\s*[-\x{2013}]\s*\d{1,4})?(?:\s*[:,]\s*["\x{201c}]([^"\x{201d}\]]{3,240})["\x{201d}])?"#)
        let text = answer as NSString
        func separator(_ part: String) -> Bool { part.allSatisfy { $0.isWhitespace || $0 == ";" || $0 == "," } }
        var linked = ""
        var last = 0
        for group in brackets.matches(in: answer, range: NSRange(location: 0, length: text.length)) {
            let inner = text.substring(with: group.range(at: 1)) as NSString
            var links: [String] = []
            var end = 0, paper = 1, whole = true
            for match in cite.matches(in: inner as String, range: NSRange(location: 0, length: inner.length)) {
                guard separator(inner.substring(with: NSRange(location: end, length: match.range.location - end))) else {
                    whole = false
                    break
                }
                end = match.range.location + match.range.length
                let marker = match.range(at: 1).location == NSNotFound ? "" : inner.substring(with: match.range(at: 1))
                if let number = Int(marker) { paper = number }
                guard paper >= 1, paper <= documents.count, !documents[paper - 1].isEmpty else {
                    whole = false
                    break
                }
                let page = inner.substring(with: match.range(at: 2))
                var link = "owelk://document/\(documents[paper - 1])#page=\(page)"
                if match.range(at: 3).location != NSNotFound {
                    let quote = inner.substring(with: match.range(at: 3)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    // Qt's toPercentEncoding: only ASCII letters, digits and -._~ stay as they are.
                    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
                    link += "&q=" + (quote.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
                }
                links.append("[\(marker.isEmpty ? "" : "P\(marker) ")p. \(page)](\(link))")
            }
            guard whole, !links.isEmpty,
                  separator(inner.substring(from: end)) else { continue }
            linked += text.substring(with: NSRange(location: last, length: group.range.location - last)) + links.joined(separator: "; ")
            last = group.range.location + group.range.length
        }
        return linked + text.substring(from: last)
    }

    /// The reader's preferred language by name ("" for the paper's own), as the desktop's `aiLanguageName`.
    static func languageName(_ language: String) -> String {
        let names = ["ko": "Korean", "en": "English", "ja": "Japanese", "zh": "Simplified Chinese", "de": "German",
                     "fr": "French", "es": "Spanish"]
        return language == "source" ? "" : names[language] ?? "Korean"
    }

    private static func clip(_ text: String, _ budget: Int, _ cut: inout Bool) -> String {
        guard text.count > budget else { return text }
        cut = true
        return String(text.prefix(budget)) + "\n[…truncated]"
    }

    /// A paper's text page by page, each marked "[Page N]" as the desktop marks it, so answers can cite places.
    static func paperText(of document: PDFDocument) -> String { paperText(pages(of: document)) }

    static func paperText(_ pages: [String]) -> String {
        pages.enumerated().compactMap { index, text in text.isEmpty ? nil : "[Page \(index + 1)] " + text }
            .joined(separator: "\n")
    }

    /// Each page's text ("" for a page without any).
    static func pages(of document: PDFDocument) -> [String] {
        (0..<document.pageCount).map { index in
            document.page(at: index)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
    }

    /// An answer's citations of the paper, [p. 3: "exact words"], [p. 3] or [pp. 3-4], as links to their page.
    static func linkingPages(_ answer: String) -> String {
        // Not one the desktop has linked already ([p. 3](owelk://document/…)).
        let pattern = #"\[(pp?)\. (\d+)(?:[-–]\d+)?(?::\s*"[^"\]]*")?\](?!\()"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return answer }
        var result = answer
        for match in expression.matches(in: answer, range: NSRange(answer.startIndex..., in: answer)).reversed() {
            guard let whole = Range(match.range, in: result), let number = Range(match.range(at: 2), in: result) else {
                continue
            }
            let page = String(result[number])
            let label = String(result[whole]).dropFirst().dropLast().replacingOccurrences(of: "[", with: "(")
                .replacingOccurrences(of: "]", with: ")")
            result.replaceSubrange(whole, with: "[\(label)](owelk-page:\(page))")
        }
        return result
    }
}
