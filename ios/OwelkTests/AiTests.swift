import PDFKit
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
