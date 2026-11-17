import PDFKit
import UIKit
import XCTest
@testable import Owelk

/// What the iPad asks the AI and how it reads the answer (no request is sent).
final class AiTests: XCTestCase {
    func testThePromptIsTheDesktops() throws {
        let document = try XCTUnwrap(PDFDocument(url: ConformanceTests.addedPdf))
        let text = AiPrompt.paperText(of: document)
        XCTAssertTrue(text.hasPrefix("[Page 1] "))
        let summary = AiPrompt.build(.summary, title: "Echoes", paperText: text, language: "ko", level: "easy")
        XCTAssertTrue(summary.system.contains("Answer in Korean"))
        XCTAssertTrue(summary.system.contains("a student new to this field"))
        XCTAssertTrue(summary.system.contains("[p. N: \"exact words\"]"))
        XCTAssertTrue(summary.context.contains("Title: Echoes"))
        XCTAssertTrue(summary.context.contains("<paper_text>\n[Page 1]"))
        XCTAssertTrue(summary.text.contains("- Key idea: …"))

        let asked = AiPrompt.build(.ask("왜 이 방법인가요?"), title: "", paperText: text, selection: "the walls",
                                   language: "en", level: "brief")
        XCTAssertTrue(asked.system.contains("Answer in the language of the reader's request."))
        XCTAssertTrue(asked.system.contains("Be brief"))
        XCTAssertTrue(asked.text.hasPrefix("<selection>\nthe walls\n</selection>"))
        XCTAssertTrue(asked.text.hasSuffix("왜 이 방법인가요?"))

        let long = AiPrompt.build(.explain, title: "", paperText: String(repeating: "a", count: 70000))
        XCTAssertTrue(long.context.contains("[…truncated]"))
        XCTAssertTrue(long.text.contains("Some material was shortened"))
    }

    func testPageCitationsOpenTheirPage() {
        XCTAssertEqual(AiPrompt.linkingPages(#"It holds [p. 3: "the walls echo"]."#),
                       #"It holds [p. 3: "the walls echo"](owelk-page:3)."#)
        XCTAssertEqual(AiPrompt.linkingPages("See [pp. 4-5] and [p. 7]."),
                       "See [pp. 4-5](owelk-page:4) and [p. 7](owelk-page:7).")
        XCTAssertEqual(AiPrompt.linkingPages("[1] stays"), "[1] stays")
        // The desktop's answers come linked already: the link stays as it is.
        let linked = "See [p. 3](owelk://document/d1#page=3&q=the%20walls)."
        XCTAssertEqual(AiPrompt.linkingPages(linked), linked)
        let runs = AnswerText.inline(linked).runs.compactMap(\.link)
        XCTAssertEqual(runs.map(\.absoluteString), ["owelk://document/d1#page=3&q=the%20walls"])
        XCTAssertEqual(String(AnswerText.inline(linked).characters), "See p. 3.")
    }

    /// The places answers and notes link to: the desktop's (paper, page, quoted words) and the iPad's page citations.
    func testPaperLinks() throws {
        let desktop = try XCTUnwrap(URL(string: "owelk://document/06e20db6-035d#page=3&q=define%203D%20points%20w.r.t."))
        XCTAssertEqual(PaperLink(desktop), PaperLink(document: "06e20db6-035d", page: 3, quote: "define 3D points w.r.t."))
        let paper = try XCTUnwrap(URL(string: "owelk://document/7496cf2a"))
        XCTAssertEqual(PaperLink(paper), PaperLink(document: "7496cf2a", page: nil, quote: nil))
        XCTAssertEqual(PaperLink(try XCTUnwrap(URL(string: "owelk-page:12"))), PaperLink(document: "", page: 12, quote: nil))
        XCTAssertNil(PaperLink(try XCTUnwrap(URL(string: "https://www.youtube.com/watch?v=x"))))
        XCTAssertNil(PaperLink(try XCTUnwrap(URL(string: "owelk://note/n1"))))

        // The quoted words are picked out on their page, or their first words where the page breaks them otherwise.
        let document = try XCTUnwrap(PDFDocument(url: ConformanceTests.addedPdf))
        let text = try XCTUnwrap(document.page(at: 0)?.string)
        let first = text.split(whereSeparator: \.isWhitespace).prefix(4).joined(separator: " ")
        let whole = try XCTUnwrap(PaperLink.find(first, onPage: 0, of: document))
        XCTAssertEqual(whole.string?.split(whereSeparator: \.isWhitespace).joined(separator: " "), first)
        let broken = try XCTUnwrap(PaperLink.find(first + " zzqx never written here", onPage: 0, of: document))
        XCTAssertEqual(broken.pages.first, document.page(at: 0))
        XCTAssertNil(PaperLink.find("zzqx never written here", onPage: 0, of: document))
    }

    func testRequestsAreTheDesktops() throws {
        let prompt = AiPrompt(system: "S", context: "PAPER", text: "Q")
        let claude = try AiClient.urlRequest(AiRequest(service: .claude, model: "claude-opus-5-5", key: "k", prompt: prompt,
                                                       history: [("user", "a"), ("assistant", "b")]))
        XCTAssertEqual(claude.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(claude.value(forHTTPHeaderField: "x-api-key"), "k")
        XCTAssertEqual(claude.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(claude.value(forHTTPHeaderField: "anthropic-beta"), "server-side-fallback-2026-07-01")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(claude.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["system"] as? String, "S")
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "medium")
        XCTAssertNil(body["thinking"])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 3)
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["text"] as? String, "PAPER")
        XCTAssertNotNil(content.first?["cache_control"], "the paper is cached")
        XCTAssertEqual(content.last?["text"] as? String, "Q")

        let haiku = try AiClient.urlRequest(AiRequest(service: .claude, model: "claude-haiku-5-5", key: "k", prompt: prompt))
        let small = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(haiku.httpBody)) as? [String: Any])
        XCTAssertNil(small["fallbacks"])
        XCTAssertNil(haiku.value(forHTTPHeaderField: "anthropic-beta"))

        let openai = try AiClient.urlRequest(AiRequest(service: .openai, model: "gpt-5", key: "k", prompt: prompt))
        XCTAssertEqual(openai.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(openai.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(openai.httpBody)) as? [String: Any])
        XCTAssertEqual(request["instructions"] as? String, "S")
        XCTAssertEqual((request["reasoning"] as? [String: Any])?["effort"] as? String, "medium")

        XCTAssertThrowsError(try AiClient.urlRequest(AiRequest(service: .claude, model: "m", key: "", prompt: prompt))) {
            XCTAssertTrue(($0 as? AiError)?.message.contains("Settings") ?? false)
        }
    }

    /// The models offered as the desktop offers them: Anthropic's list, and from OpenAI's list only the chat models,
    /// newest first, with efforts where they reason; a model without efforts is asked without one.
    func testModelsAreTheDesktops() throws {
        XCTAssertEqual(AiModel.claude.map(\.id), ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-1"])
        XCTAssertTrue(AiModel.claude[2].efforts.isEmpty, "Haiku has no efforts")
        let list = Data(#"{"data":[{"id":"gpt-4o"},{"id":"text-embedding-3-large"},{"id":"gpt-5"},{"id":"o3"},"#.utf8)
            + Data(#"{"id":"whisper-1"},{"id":"gpt-4o-realtime-preview"},{"id":"dall-e-3"},{"id":"gpt-5-mini"},"#.utf8)
            + Data(#"{"id":"gpt-image-1"},{"id":"omni-moderation-latest"},{"id":"gpt-5"},{"id":"davinci-002"}]}"#.utf8)
        let models = AiModels.openAi(list)
        XCTAssertEqual(models.map(\.id), ["o3", "gpt-5-mini", "gpt-5", "gpt-4o"])
        XCTAssertEqual(models.first { $0.id == "gpt-5" }?.efforts, ["low", "medium", "high"])
        XCTAssertEqual(models.first { $0.id == "gpt-4o" }?.efforts, [])
        XCTAssertTrue(AiModels.openAi(Data("nonsense".utf8)).isEmpty)

        let prompt = AiPrompt(system: "S", context: "", text: "Q")
        for (service, model) in [(AiService.claude, "claude-haiku-5-5"), (.openai, "gpt-4o"), (.openai, "gpt-5")] {
            let request = try AiClient.urlRequest(AiRequest(service: service, model: model, key: "k", prompt: prompt,
                                                            effort: ""))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertNil(body["output_config"], model)
            XCTAssertNil(body["reasoning"], model)
        }
        let high = try AiClient.urlRequest(AiRequest(service: .claude, model: "claude-sonnet-5-5", key: "k", prompt: prompt,
                                                     effort: "xhigh"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(high.httpBody)) as? [String: Any])
        XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "xhigh")
    }

    func testStreamsAreRead() throws {
        var claude = AiStreamReader(service: .claude, model: "claude-opus-5-5")
        XCTAssertEqual(try claude.read(["type": "message_start", "message": ["model": "claude-opus-5-5"]]), [])
        XCTAssertEqual(try claude.read(["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Hi"]]),
                       [.text("Hi")])
        XCTAssertEqual(try claude.read(["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "…"]]), [])
        XCTAssertEqual(try claude.read(["type": "message_delta", "delta": ["stop_reason": "max_tokens"]]), [])
        XCTAssertEqual(try claude.read(["type": "message_stop"]), [.finished(model: "claude-opus-5-5", cutOff: true)])

        var declined = AiStreamReader(service: .claude, model: "m")
        _ = try declined.read(["type": "message_delta", "delta": ["stop_reason": "refusal"]])
        XCTAssertThrowsError(try declined.read(["type": "message_stop"]))

        var openai = AiStreamReader(service: .openai, model: "gpt-5")
        XCTAssertEqual(try openai.read(["type": "response.output_text.delta", "delta": "Yo"]), [.text("Yo")])
        XCTAssertEqual(try openai.read(["type": "response.completed", "response": ["model": "gpt-5-2025"]]),
                       [.finished(model: "gpt-5-2025", cutOff: false)])
        var failed = AiStreamReader(service: .openai, model: "gpt-5")
        XCTAssertThrowsError(try failed.read(["type": "response.failed", "response": ["error": ["message": "bad"]]]))
    }

    /// Web search as the desktop asks for it (the filtering tool on current Claude models), its status, the pages
    /// cited listed under the answer when the text does not link them, and a pause with nothing written.
    func testWebSearch() throws {
        let prompt = AiPrompt(system: "S", context: "", text: "Q")
        func body(_ service: AiService, _ model: String) throws -> [String: Any] {
            let request = try AiClient.urlRequest(AiRequest(service: service, model: model, key: "k", prompt: prompt,
                                                            webSearch: true))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        }
        let tool = try XCTUnwrap((body(.claude, "claude-opus-5-5")["tools"] as? [[String: Any]])?.first)
        XCTAssertEqual(tool["type"] as? String, "web_search_20260209")
        XCTAssertEqual(tool["name"] as? String, "web_search")
        XCTAssertEqual(tool["max_uses"] as? Int, 5)
        XCTAssertEqual((try body(.claude, "claude-haiku-5-5")["tools"] as? [[String: Any]])?.first?["type"] as? String,
                       "web_search_20250305")
        let openai = try body(.openai, "gpt-5")
        XCTAssertEqual((openai["tools"] as? [[String: Any]])?.first?["type"] as? String, "web_search")
        XCTAssertEqual(openai["max_tool_calls"] as? Int, 5)
        XCTAssertNil(try AiClient.urlRequest(AiRequest(service: .claude, model: "claude-opus-5-5", key: "k", prompt: prompt))
            .httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["tools"])

        var claude = AiStreamReader(service: .claude, model: "claude-opus-5-5")
        XCTAssertEqual(try claude.read(["type": "content_block_start", "index": 0,
                                        "content_block": ["type": "server_tool_use", "name": "web_search"]]),
                       [.status("Searching the web…")])
        _ = try claude.read(["type": "content_block_delta", "index": 0,
                             "delta": ["type": "input_json_delta", "partial_json": "{\"query\": \"CroCo  v2\"}"]])
        XCTAssertEqual(try claude.read(["type": "content_block_stop", "index": 0]), [.status("Searching the web: CroCo v2")])
        _ = try claude.read(["type": "content_block_delta", "index": 2, "delta": ["type": "text_delta",
                                                                                 "text": "See [it](https://a.org/x)."]])
        for (url, title) in [("https://a.org/x", "A"), ("https://b.org/y (2)", "B [draft]"), ("ftp://c", "C")] {
            _ = try claude.read(["type": "content_block_delta", "index": 2, "delta": ["type": "citations_delta",
                "citation": ["type": "web_search_result_location", "url": url, "title": title]]])
        }
        XCTAssertEqual(try claude.read(["type": "message_stop"]), [
            .text("\n\nSources:\n- [B (draft)](https://b.org/y%20%282%29)"),
            .finished(model: "claude-opus-5-5", cutOff: false),
        ])
        var paused = AiStreamReader(service: .claude, model: "m")
        _ = try paused.read(["type": "message_delta", "delta": ["stop_reason": "pause_turn"]])
        XCTAssertThrowsError(try paused.read(["type": "message_stop"]))

        var gpt = AiStreamReader(service: .openai, model: "gpt-5")
        XCTAssertEqual(try gpt.read(["type": "response.output_item.added",
                                     "item": ["type": "web_search_call", "action": ["query": "dust3r"]]]),
                       [.status("Searching the web: dust3r")])
        _ = try gpt.read(["type": "response.output_text.annotation.added",
                          "annotation": ["type": "url_citation", "url": "https://d.org", "title": ""]])
        XCTAssertEqual(try gpt.read(["type": "response.completed", "response": ["model": "gpt-5"]]),
                       [.text("\n\nSources:\n- [d.org](https://d.org)"), .finished(model: "gpt-5", cutOff: false)])

        let asked = AiPrompt.build(.ask("Q"), title: "T", paperText: "[Page 1] x", language: "ko", nameChat: true,
                                   followUps: true, webSearch: true)
        XCTAssertTrue(asked.system.contains("<chat_title>name</chat_title>"))
        XCTAssertTrue(asked.system.contains("<followups>\nquestion\nquestion\n</followups>"))
        XCTAssertTrue(asked.system.contains("You can search the web."))
        XCTAssertFalse(AiPrompt.build(.ask("Q"), title: "T", paperText: "x").system.contains("<chat_title>"))
    }

    /// An answer's parts, as the desktop splits them: its name and the questions to ask next taken out once it is
    /// in, the notes it proposes as cards, its marks left out, and blocks still being written hidden.
    func testAnswerParts() {
        var answer = "Answer.\n\n<chat_title>“CroCo 사전학습.”</chat_title>\n<followups>\n- 왜?\n2) How?\n\n3. Then?\n4. More?\n</followups>"
        XCTAssertEqual(AnswerParts.takeTitle(&answer), "CroCo 사전학습")
        XCTAssertEqual(AnswerParts.takeFollowUps(&answer), ["왜?", "How?", "Then?"])
        XCTAssertEqual(answer, "Answer.")
        var stopped = "Text <chat_title>half"
        XCTAssertEqual(AnswerParts.takeTitle(&stopped), "")
        XCTAssertEqual(stopped, "Text")

        let parts = AnswerParts.of("""
            Intro.
            <note_new title="Big &quot;picture&quot;">
            # Plan
            Read §3.
            </note_new>
            <marks>
            <mark page="1" kind="highlight" type="claim" quote="exact words here">why</mark>
            </marks>
            <note_update id="n1" title="Old">New body</note_update>
            Outro.
            """)
        XCTAssertEqual(parts.text, "Intro.\n\n\n\nOutro.", "blocks out, their lines left (drawn as one gap)")
        XCTAssertEqual(parts.notes, [AnswerParts.Note(id: "", title: "Big \"picture\"", body: "# Plan\nRead §3."),
                                     AnswerParts.Note(id: "n1", title: "Old", body: "New body")])
        XCTAssertTrue(parts.plain.contains("# Plan\nRead §3.") && parts.plain.contains("New body"))
        XCTAssertFalse(parts.plain.contains("<mark"))
        XCTAssertFalse(parts.preparing)
        let coming = AnswerParts.of("So far <note_new title=\"x\">half")
        XCTAssertEqual(coming.text, "So far")
        XCTAssertTrue(coming.preparing)
        XCTAssertEqual(AnswerParts.of("Done.\n<chat_title>Name</chat_title>\n<followups>\nA?").text, "Done.")

        // A reading guide's marks, read as the desktop reads them.
        let marks = AnswerParts.marks("""
            <mark page="2" kind="highlight" type="term" quote="a pointmap  is a dense
            2D field of 3D points">The <b>key</b> object $X$.</mark>
            <mark page="3" kind="region" type="result" figure="Figure 3">What it shows.</mark>
            <mark page="4" kind="text" type="claim" quote="our main result holds here">Main result</mark>
            <mark page="5" kind="sparkle" type="nonsense" quote="falls back to a highlight">x</mark>
            <mark page="0" quote="page zero is not a page at all">x</mark>
            <mark page="6" quote="short">x</mark>
            <mark page="7" kind="region">no figure</mark>
            <mark page="8" kind="text" quote="a label needs its text">  </mark>
            <mark page="9" quote="&quot;escaped&quot; &amp; kept as written">x</mark>
            """)
        XCTAssertEqual(marks.map(\.page), [2, 3, 4, 5, 9])
        XCTAssertEqual(marks[0], AnswerParts.Mark(page: 2, kind: "highlight", type: "term",
                                                  quote: "a pointmap is a dense 2D field of 3D points", figure: "",
                                                  body: "The key object $X$."))
        XCTAssertEqual(marks[1].figure, "Figure 3")
        XCTAssertEqual(marks[3].kind, "highlight")
        XCTAssertEqual(marks[3].type, "claim")
        XCTAssertEqual(marks[4].quote, "\"escaped\" & kept as written")
        let guide = AnswerParts.of("Read §2 first.\n<marks>\n<mark page=\"1\" quote=\"the walls echo all night\">Why.</mark>\n</marks>")
        XCTAssertEqual(guide.text, "Read §2 first.")
        XCTAssertEqual(guide.marks.count, 1)
        XCTAssertTrue(guide.plain.hasSuffix("- p. 1 · “the walls echo all night” — Why."))

        let asked = AiPrompt.build(.guide, title: "T", paperText: "[Page 1] x", guideMode: "concise")
        XCTAssertTrue(asked.text.hasPrefix("Make a reading guide for this paper"))
        XCTAssertTrue(asked.system.contains("<marks>\n<mark page=\"N\" kind=\"highlight\" type=\"claim\" quote=\"exact words\">"))
        XCTAssertTrue(asked.system.contains("Be brief: about one mark for every three pages"))
        XCTAssertTrue(asked.system.contains("(or for a reading guide: one short new note"))
        let plainAsk = AiPrompt.build(.ask("Q"), title: "T", paperText: "x")
        XCTAssertFalse(plainAsk.system.contains("<marks>"))
        XCTAssertTrue(plainAsk.system.contains("<note_new title=\"Title\">Markdown</note_new>"))
    }

    /// Attachments as the desktop sends them: pictures as image blocks with this turn, other papers each under
    /// its marker with the several-papers citation rule, and their citations stored as links to each paper's place.
    func testAttachmentsAreSentAsOnTheDesktop() throws {
        let prompt = AiPrompt.build(.ask("Compare"), title: "A", paperText: "=== P1: A ===\n[Page 1] a\n=== P2: B ===\n[Page 1] b\n",
                                    markers: ["P1: A", "P2: B"], budget: 1_800_000, images: ["Page 3", ""])
        XCTAssertTrue(prompt.system.contains("(P1: A; P2: B; a paper whose text is not repeated"))
        XCTAssertTrue(prompt.system.contains("[P2 p. N: \"exact words\"]"))
        XCTAssertFalse(prompt.system.contains("cite its place right after it as [p. N"))
        XCTAssertTrue(prompt.text.hasSuffix("Compare\n\nAttached from the paper: Page 3."))
        XCTAssertTrue(AiPrompt.build(.ask("Q"), title: "A", paperText: "x", images: [""]).text.hasSuffix("An image is attached."))
        XCTAssertEqual(AiPrompt.room(for: .claude, conversation: 100), 1_799_900)
        XCTAssertEqual(AiPrompt.room(for: .openai, conversation: 700_000), 20000, "never below the floor")

        let png = Data([0x89, 0x50])
        let claude = try AiClient.urlRequest(AiRequest(service: .claude, model: "claude-opus-5-5", key: "k",
                                                       prompt: AiPrompt(system: "S", context: "PAPER", text: "Q"), images: [png]))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(claude.httpBody)) as? [String: Any])
        let content = try XCTUnwrap((body["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["text", "image", "text"])
        XCTAssertEqual((content[1]["source"] as? [String: Any])?["data"] as? String, png.base64EncodedString())
        let openai = try AiClient.urlRequest(AiRequest(service: .openai, model: "gpt-5", key: "k",
                                                       prompt: AiPrompt(system: "S", context: "", text: "Q"), images: [png]))
        let input = try XCTUnwrap((JSONSerialization.jsonObject(with: try XCTUnwrap(openai.httpBody)) as? [String: Any])?["input"]
                                  as? [[String: Any]])
        let parts = try XCTUnwrap(input.last?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.last?["type"] as? String, "input_image")
        XCTAssertEqual(parts.last?["image_url"] as? String, "data:image/png;base64," + png.base64EncodedString())

        let linked = AiPrompt.withPageLinks(#"One [p. 2: "the walls echo"], two [P2 p. 5; P1 pp. 3-4: "x y z"], "#
                                            + #"none [P3 p. 1], text [see p. 2], link [p. 1](owelk://x)."#,
                                            documents: ["d1", "d2"])
        XCTAssertEqual(linked, "One [p. 2](owelk://document/d1#page=2&q=the%20walls%20echo), two "
                       + "[P2 p. 5](owelk://document/d2#page=5); [P1 p. 3](owelk://document/d1#page=3&q=x%20y%20z), "
                       + "none [P3 p. 1], text [see p. 2], link [p. 1](owelk://x).")
        XCTAssertTrue(AiPrompt.withPageLinks(#"[p. 1: "벽이 울린다"]"#, documents: ["d"]).contains("q=%EB%B2%BD"))

        let wide = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 1000)).image { _ in }
        let picture = try XCTUnwrap(AiChat.png(wide).flatMap(UIImage.init(data:)))
        XCTAssertEqual(picture.size.width * picture.scale, 1568)
        XCTAssertEqual(picture.size.height * picture.scale, 523)
    }

    /// Papers attached to a chat stay with it for every question; a question that fails gives its attachments back,
    /// once, and Apple Intelligence takes none.
    @MainActor
    func testAttachedPapersStayWithTheChat() async throws {
        func paper(_ id: String) -> Paper {
            Paper(id: id, sha256: id, documentId: "d" + id, title: id.uppercased(), authors: "", year: "",
                  readingState: "unread", favorite: false, addedAt: "", collections: [], tags: [], openedAt: "", hasFile: true)
        }
        let chat = AiChat(paper: paper("a"), document: { nil })
        chat.attach(paper("a"))
        chat.attach(paper("b"))
        chat.attach(paper("b"))
        chat.attach(picture: UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in })
        XCTAssertEqual(chat.pending.compactMap(\.paper?.id), ["b"], "not its own paper, not twice")
        let service = AiSettings.service, model = AiSettings.model(for: service)
        defer { AiSettings.choose(model, of: service) }
        AiSettings.choose("claude-opus-5-5", of: .claude)
        let key = AiSettings.key(for: .claude)
        AiSettings.setKey("", for: .claude)
        defer { AiSettings.setKey(key, for: .claude) }
        chat.draft = "Compare"
        chat.ask()
        XCTAssertEqual(chat.reading.map(\.id), ["b"], "read from now on")
        XCTAssertEqual(chat.turns.last?.context["papers"] as? [String], ["B"])
        for _ in 0..<100 where chat.running { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(chat.turns.last?.error, "no key")
        XCTAssertEqual(chat.pending.count, 2, "given back to ask again")
        XCTAssertTrue(chat.reading.isEmpty, "not twice when asked again")
        chat.clear()
        XCTAssertTrue(chat.pending.isEmpty && chat.reading.isEmpty)

        chat.attach(paper("c"))
        AiSettings.choose(AppleModel.id, of: .apple)
        chat.draft = "Compare"
        chat.ask()
        XCTAssertEqual(chat.turns.last?.error?.hasPrefix("Apple Intelligence reads only this paper"), true)
        XCTAssertEqual(chat.pending.count, 1, "kept for another model")
    }

    func testAnswersAreDrawnLineByLine() {
        XCTAssertEqual(AnswerText.lines("A\n\n\n- b\n\nc"), ["A", "", "- b", "", "c"])
        let linked = AnswerText.inline(#"See [p. 2: "x y"]"#)
        XCTAssertTrue(linked.runs.contains { $0.link?.absoluteString == "owelk-page:2" })
    }

    /// A conversation from any computer reads as questions with their answers: what the reader typed when the
    /// desktop kept it apart from what was sent.
    func testChatsReadAsTurns() {
        func message(_ role: String, _ content: String, display: String = "", at time: String) -> AiMessage {
            AiMessage(id: time, role: role, content: content, display: display, model: role == "user" ? "" : "m",
                      createdAt: time)
        }
        let turns = AiChat.turns(of: [
            message("assistant", "Stray", at: "1"),
            message("user", "<paper>…</paper>\n\nWhy?", display: "Why?", at: "2"),
            message("assistant", "Because.", at: "3"),
            message("user", "And then?", at: "4"),
        ])
        XCTAssertEqual(turns.map(\.asked), ["Why?", "And then?"])
        XCTAssertEqual(turns.map(\.sent), ["<paper>…</paper>\n\nWhy?", "And then?"])
        XCTAssertEqual(turns.map(\.answer), ["Because.", ""])
        XCTAssertEqual(turns.first?.model, "m")
        let kept = AiChat.turns(of: [
            AiMessage(id: "1", role: "user", content: "Q", display: "", model: "", createdAt: "1",
                      contextJson: #"{"webSearch":true}"#),
            AiMessage(id: "2", role: "assistant", content: "A", display: "", model: "m", createdAt: "1",
                      contextJson: #"{"cutOff":true,"followUps":["Next?",""]}"#),
        ])
        XCTAssertEqual(kept.first?.followUps, ["Next?"])
        XCTAssertEqual(kept.first?.cutOff, true)
        XCTAssertEqual(QuestionChips.chips(kept.first?.context ?? [:]).map(\.text), ["Web search"])
        // A Mac question with this paper, a picture from the paper and another PDF (the desktop's context_json).
        let mac = AiMessage(id: "3", role: "user", content: "Q", display: "", model: "", createdAt: "2", contextJson: """
            {"action":"ask","attachments":["paper","image","papers"],"images":["Figure 3 · p. 5"],
             "imageFiles":["file:///Users/u/Library/Application%20Support/Owelk/ai-attachments/3f2a.png"],
             "papers":["lecture-notes"],"paperCount":2,"unread":["scan"],"webSearch":false}
            """).context
        let chips = QuestionChips.chips(mac, paper: "VGGT")
        XCTAssertEqual(chips.map(\.text), ["Paper · VGGT", "Figure 3 · p. 5", "Paper · lecture-notes", "Not read · scan"])
        XCTAssertEqual(chips[1].picture, "3f2a.png")
        XCTAssertFalse(turns.contains(where: \.running))
    }

    /// The AI's window: at first at the top right, then where it was left, always inside the reader and no smaller than
    /// it can be used.
    func testTheWindowStaysInside() {
        let area = CGSize(width: 1366, height: 938)
        let first = FloatingAiPanel.frame(in: area, at: nil, width: 400, height: 560)
        XCTAssertEqual(first, CGRect(x: 950, y: 16, width: 400, height: 560))
        let moved = FloatingAiPanel.frame(in: area, at: CGPoint(x: 2000, y: -300), width: 400, height: 560)
        XCTAssertEqual(moved.maxX, area.width - 8)
        XCTAssertEqual(moved.minY, 8)
        let tiny = FloatingAiPanel.frame(in: area, at: CGPoint(x: 100, y: 100), width: 10, height: 10)
        XCTAssertEqual(tiny.size, FloatingAiPanel.smallest)
        let huge = FloatingAiPanel.frame(in: area, at: .zero, width: 5000, height: 5000)
        XCTAssertEqual(huge.size, CGSize(width: area.width - 16, height: area.height - 16))
    }

    /// Moving the window follows the drag inside the reader; sizing it from a corner keeps its top and other side
    /// where they are, so the window at the right edge grows wider from its left corner and never slides away.
    func testTheWindowMovesAndSizesInside() {
        let area = CGSize(width: 1366, height: 938)
        let first = FloatingAiPanel.frame(in: area, at: nil, width: 400, height: 560)
        XCTAssertEqual(FloatingAiPanel.moved(first, by: CGSize(width: -300, height: 100), in: area),
                       CGRect(x: 650, y: 116, width: 400, height: 560))
        XCTAssertEqual(FloatingAiPanel.moved(first, by: CGSize(width: 500, height: -100), in: area).origin,
                       CGPoint(x: 958, y: 8))

        let wider = FloatingAiPanel.sized(first, by: CGSize(width: -200, height: 100), from: .left, in: area)
        XCTAssertEqual(wider, CGRect(x: 750, y: 16, width: 600, height: 660))
        XCTAssertEqual(wider.maxX, first.maxX)
        let stuck = FloatingAiPanel.sized(first, by: CGSize(width: 300, height: 2000), from: .right, in: area)
        XCTAssertEqual(stuck, CGRect(x: 950, y: 16, width: 408, height: 914))
        let small = FloatingAiPanel.sized(first, by: CGSize(width: 900, height: -900), from: .left, in: area)
        XCTAssertEqual(small, CGRect(x: 1050, y: 16, width: 300, height: 260))
        let widest = FloatingAiPanel.sized(first, by: CGSize(width: -3000, height: 0), from: .left, in: area)
        XCTAssertEqual(widest.minX, 8)
        XCTAssertEqual(widest.maxX, first.maxX)
    }
}
