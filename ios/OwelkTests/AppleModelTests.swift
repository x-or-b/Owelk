import XCTest
@testable import Owelk

/// Apple Intelligence on the iPad: the parts of the paper it reads, fitted to its room, and (where the model runs
/// here) an answer from it.
final class AppleModelTests: XCTestCase {
    private let pages = [
        "VGGT-SLAM 2.0\nAbstract. We present a dense SLAM system.",
        "Introduction. Submaps are aligned\nwith a factor graph over SL(4).",
        "Method. We define 3D points w.r.t. their respective\ncamera frame instead of the first frame.",
        "Experiments. Results on TUM.",
        "Results continue.",
        "VI. Conclusion\nWe showed consistent scale across submaps.",
    ]

    func testTheModelReadsWhatTheRequestIsAbout() {
        // A selection is found on its page across the line break, and kept around.
        let explained = AppleModel.excerpts(for: .explain, pages: pages, current: 0,
                                            selection: "their respective camera frame")
        XCTAssertEqual(explained.map(\.page), [3])
        XCTAssertNotNil(explained.first?.anchor)
        // Not found: the page being read.
        XCTAssertEqual(AppleModel.excerpts(for: .explain, pages: pages, current: 4, selection: "nowhere at all").map(\.page), [5])
        // A summary: the start and the conclusion.
        let summary = AppleModel.excerpts(for: .summary, pages: pages, current: 3, selection: "")
        XCTAssertEqual(summary.map(\.page), [1, 2, 6])
        XCTAssertTrue(summary.last?.text.hasPrefix("Conclusion") == true)
        // A question: the paper's start and the pages being read.
        XCTAssertEqual(AppleModel.excerpts(for: .ask("Why SL(4)?"), pages: pages, current: 3, selection: "").map(\.page), [1, 4, 5])
        XCTAssertEqual(AppleModel.excerpts(for: .ask("Why?"), pages: pages, current: 0, selection: "").map(\.page), [1, 2])

        // Shortened around the passage asked about.
        let page = AppleModel.Excerpt(page: 1, text: String(repeating: "a", count: 100) + "HERE" + String(repeating: "b", count: 100),
                                      anchor: 100)
        let short = page.shortened(to: 20)
        XCTAssertEqual(short.text.count, 20)
        XCTAssertTrue(short.text.contains("HERE"))
    }

    /// The prompt is cut down (pages first) until it fits, and the request itself is always at its end.
    func testThePromptFitsTheRoom() async throws {
        let long = Array(repeating: String(repeating: "word ", count: 2000), count: 3)
        let excerpts = AppleModel.excerpts(for: .ask("What is the method?"), pages: long, current: 1, selection: "")
        let tokens: (String) async throws -> Int = { $0.count / 4 }
        let prompt = try await AppleModel.prompt(for: .ask("What is the method?"), title: "Echoes", excerpts: excerpts,
                                                 selection: "", earlier: [(asked: "Earlier?", answer: "Yes.")],
                                                 room: 1000, count: tokens)
        let used = try await tokens(prompt)
        XCTAssertLessThanOrEqual(used, 1000)
        XCTAssertTrue(prompt.hasSuffix("What is the method?"))
        XCTAssertTrue(prompt.contains("Title: Echoes"))
        XCTAssertTrue(prompt.contains("Reader: Earlier?"))
        XCTAssertTrue(AppleModel.instructions(for: .explain, language: "ko", level: "easy").contains("Answer in Korean."))
        XCTAssertTrue(AppleModel.instructions(for: .ask("왜?"), language: "ko", level: "brief")
            .contains("language of the reader's question"))
    }

    /// Where Apple Intelligence runs (a Mac with it on runs the simulator's), a passage is explained.
    @MainActor
    func testAnAnswerFromTheModel() async throws {
        guard #available(iOS 26.4, *), AppleModel.state == .ready else {
            throw XCTSkip("Apple Intelligence does not run here")
        }
        let prepared = try await AppleModel.prepare(.explain, title: "VGGT-SLAM 2.0", pages: pages, current: 2,
                                                    selection: "their respective camera frame", earlier: [])
        XCTAssertTrue(prepared.prompt.contains("[Page 3]"))
        var answer = ""
        var finished = false
        for try await event in AppleModel.stream(prepared) {
            switch event {
            case let .text(part): answer += part
            case let .rewrite(whole): answer = whole
            case .finished: finished = true
            case .status: break
            }
        }
        XCTAssertTrue(finished)
        XCTAssertFalse(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        print("APPLE answer: \(answer.replacingOccurrences(of: "\n", with: " ⏎ "))")
    }
}
