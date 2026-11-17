import SwiftUI
import XCTest
@testable import Owelk

/// LaTeX math in answers and notes: found as the desktop finds it, and drawn by MicroTeX.
@MainActor
final class MathTests: XCTestCase {
    /// The desktop's cases (`tests/ResearchStoreTest.cpp`, markdownHtml): three formulas, the set-apart one on its own
    /// line; prices, code, escaped dollars and an unclosed formula stay text.
    func testFormulasAreFoundAsOnTheDesktop() {
        let (text, spans) = MathText.masked("Energy $E=mc^2$ with $a_1 \\cdot b_2$ and\n\n$$\\frac{a}{b}$$\n\n"
                                            + "Cost $5 and $10, `$PATH`, \\$x\\$ and $$still open")
        XCTAssertEqual(spans, [
            MathText.Span(latex: "E=mc^2", original: "$E=mc^2$", display: false),
            MathText.Span(latex: "a_1 \\cdot b_2", original: "$a_1 \\cdot b_2$", display: false),
            MathText.Span(latex: "\\frac{a}{b}", original: "$$\\frac{a}{b}$$", display: true),
        ])
        XCTAssertTrue(text.hasPrefix("Energy \u{E000} with \u{E001} and\n\n\u{E002}\n\n"))
        XCTAssertTrue(text.hasSuffix("Cost $5 and $10, `$PATH`, \\$x\\$ and $$still open"))
        XCTAssertEqual(MathText.placeholder("\u{E002}"), 2)
        XCTAssertNil(MathText.placeholder("a"))

        let (_, others) = MathText.masked("\\(x^2\\) 값$y$는 \\[\n\\sum_i i\n\\]\n```\n$z$\n```")
        XCTAssertEqual(others.map(\.latex), ["x^2", "y", "\n\\sum_i i\n"])
        XCTAssertEqual(others.map(\.display), [false, false, true])
        XCTAssertTrue(MathText.masked("No math, only $").spans.isEmpty)
    }

    /// Formulas are drawn with ink, in display style when set apart; one that cannot be read or would be enormous is
    /// not drawn (it stays as written).
    func testFormulasAreDrawn() async throws {
        var depth: CGFloat = 0
        let x = try XCTUnwrap(OwelkMath.image(ofLatex: "x", display: false, size: 20, depth: &depth))
        XCTAssertTrue(Self.inked(x), "drawn with the TeX fonts")
        XCTAssertEqual(x.renderingMode, .alwaysTemplate)
        let below = try XCTUnwrap(OwelkMath.image(ofLatex: "y_1", display: false, size: 20, depth: &depth))
        XCTAssertGreaterThan(depth, 1, "a subscript reaches below the baseline")
        XCTAssertTrue(Self.inked(below))
        let sum = try XCTUnwrap(OwelkMath.image(ofLatex: "\\sum_{i=1}^n i", display: true, size: 20, depth: &depth))
        let inLine = try XCTUnwrap(OwelkMath.image(ofLatex: "\\sum_{i=1}^n i", display: false, size: 20, depth: &depth))
        XCTAssertGreaterThan(sum.size.height, inLine.size.height, "set apart, the sum is larger")
        XCTAssertNotNil(OwelkMath.image(ofLatex: "\\text{한글} + \\mathbb{R}", display: false, size: 20, depth: &depth))
        XCTAssertNil(OwelkMath.image(ofLatex: "\\rule{2000cm}{1cm}", display: false, size: 20, depth: &depth))
        XCTAssertNotNil(OwelkMath.image(ofLatex: "\\rule{2cm}{1cm}", display: false, size: 20, depth: &depth))
        XCTAssertNil(OwelkMath.image(ofLatex: "  ", display: false, size: 20, depth: &depth))

        // Pictures to look at, when asked for (TEST_RUNNER_OWELK_MATH_PICTURES=<folder>).
        guard let folder = ProcessInfo.processInfo.environment["OWELK_MATH_PICTURES"] else { return }
        let all = #"\sum_{i=1}^n \int_0^\infty \sqrt{\frac{a}{b}}\, \mathbb{R}\, \mathcal{L}\, "#
            + #"\left(\begin{matrix}a&b\\c&d\end{matrix}\right) \alpha\beta\gamma \hat{x} \overline{AB} \text{한글}"#
        let formula = try XCTUnwrap(OwelkMath.image(ofLatex: all, display: true, size: 28, depth: &depth))
        try formula.withRenderingMode(.alwaysOriginal).pngData()?.write(to: URL(fileURLWithPath: folder + "/formula.png"))
        let answer = """
        ## Loss $\\mathcal{L}$
        The energy is $E=mc^2$, and the error $e_i = y_i - \\hat{y}_i$ goes to 0 as $n \\to \\infty$.
        - Each term $\\frac{1}{n}\\sum_i x_i^2$ is **small** (see [p. 3](owelk-page:3)).

        $$
        \\mathcal{L}(\\theta) = \\frac{1}{N}\\sum_{i=1}^{N} \\left\\| f_\\theta(x_i) - y_i \\right\\|^2
        $$

        A very long one in the line: $a_1 + a_2 + a_3 + a_4 + a_5 + a_6 + a_7 + a_8 + a_9 + a_{10} + a_{11} + a_{12} + a_{13}$.
        """
        let table = """
        | 논문 | 핵심 아이디어 | 읽는 이유 |
        |---|---|---|
        | **CroCo: Self-Supervised Pre-training** · 2022 | 다른 시점의 사진을 참고해 가려진 부분을 복원 | 공간 관계를 **사전학습**하는 원리 |
        | DUSt3R · 2023 | 사진 두 장에서 pointmap $X \\in \\mathbb{R}^{H \\times W \\times 3}$ 예측 | 깊이·카메라를 하나로 |
        """
        let tableView = AnswerText(text: table).frame(width: 640).padding(12).background(Color(uiColor: .systemBackground))
        let tableRenderer = ImageRenderer(content: tableView)
        tableRenderer.scale = 2
        try tableRenderer.uiImage?.pngData()?.write(to: URL(fileURLWithPath: folder + "/table.png"))
        let turn = AiChat.Turn(asked: "이 논문의 방법을 단계별로 정리해 줘", answer: """
            ### 방법
            1. 사진 두 장에서 **pointmap** $X$를 예측합니다.
            2. 전역 정렬로 $\\theta$를 맞춥니다.
               - 반복은 $10^3$번
            > 저자들은 이 방법이 *빠르다*고 말합니다. [p. 3](owelk-page:3)

            <marks>
            <mark page="2" kind="highlight" type="term" quote="a pointmap is a dense 2D field of 3D points">핵심 대상 $X$.</mark>
            <mark page="3" kind="region" type="result" figure="Figure 3">결과 비교.</mark>
            </marks>

            ---
            ```python
            loss = ((x - y) ** 2).mean()
            # $not math$ | a | b |
            ```
            """, running: false)
        let turnView = TurnView(turn: turn).frame(width: 420).padding(12).background(Color(uiColor: .systemBackground))
            .environmentObject(LibraryStore())
        let turnRenderer = ImageRenderer(content: turnView)
        turnRenderer.scale = 2
        try turnRenderer.uiImage?.pngData()?.write(to: URL(fileURLWithPath: folder + "/turn.png"))
        // Wide code, a wide table and a wide formula in a column as narrow as the AI window: they scroll sideways, which
        // only a view on the screen draws (ImageRenderer leaves scrolled content out).
        let wide = AnswerText(text: """
            ```
            let distance = sqrt(pow(a.x - b.x, 2) + pow(a.y - b.y, 2))  // a long line of code
            ```
            \(table)

            $a_1 + a_2 + a_3 + a_4 + a_5 + a_6 + a_7 + a_8 + a_9 + a_{10} + a_{11} + a_{12} + a_{13} + a_{14}$
            """).frame(width: 340).padding(12).background(Color(uiColor: .systemBackground))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 364, height: 700)
        let host = UIHostingController(rootView: wide)
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let shot = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            _ = host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        try shot.pngData()?.write(to: URL(fileURLWithPath: folder + "/wide.png"))
        // The AI window's composer at its narrowest: the model chip gives way, the rest stays whole.
        let paper = Paper(id: "p", sha256: "p", documentId: "d", title: "T", authors: "", year: "", readingState: "unread",
                          favorite: false, addedAt: "", collections: [], tags: [], openedAt: "", hasFile: true)
        AiSettings.choose("claude-sonnet-5-5", of: .claude)
        let waiting = AiChat(paper: paper, document: { nil })
        waiting.attach(picture: UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { context in
            UIColor.systemGray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        }, name: "Page 3")
        waiting.attach(Paper(id: "q", sha256: "q", documentId: "e", title: "DUSt3R: Geometric 3D Vision Made Easy",
                             authors: "", year: "", readingState: "unread", favorite: false, addedAt: "", collections: [],
                             tags: [], openedAt: "", hasFile: true))
        let composer = AiPanel(chat: waiting).frame(width: 300, height: 260)
            .background(Color(uiColor: .systemBackground))
        let narrow = UIWindow(windowScene: scene)
        narrow.frame = CGRect(x: 0, y: 0, width: 300, height: 260)
        let composerHost = UIHostingController(rootView: composer)
        narrow.rootViewController = composerHost
        narrow.isHidden = false
        composerHost.view.frame = narrow.bounds
        composerHost.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let composerShot = UIGraphicsImageRenderer(bounds: composerHost.view.bounds).image { _ in
            _ = composerHost.view.drawHierarchy(in: composerHost.view.bounds, afterScreenUpdates: true)
        }
        narrow.isHidden = true
        try composerShot.pngData()?.write(to: URL(fileURLWithPath: folder + "/composer.png"))
        for (name, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let view = AnswerText(text: answer).frame(width: 300).padding(12)
                .background(Color(uiColor: .systemBackground)).environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            try renderer.uiImage?.pngData()?.write(to: URL(fileURLWithPath: folder + "/answer-\(name).png"))
        }
    }

    /// Tables (GitHub's pipes) are gathered from the lines, with their alignment; a lone pipe or a row of dashes
    /// without a head is text.
    func testTablesAreRead() throws {
        let text = """
        Intro

        | 논문 | 핵심 | 연도 |
        |:---|:---:|---:|
        | **CroCo** · 2022 | a \\| b | `x|y` |
        | DUSt3R |
        After
        a | b
        ---
        """
        let blocks = AnswerBlock.blocks(text)
        XCTAssertEqual(blocks.count, 6)
        XCTAssertEqual(blocks.first, .line("Intro"))
        XCTAssertEqual(blocks[1], .line(""))
        guard case let .table(table) = blocks[2] else { return XCTFail("a table") }
        XCTAssertEqual(table.head, ["논문", "핵심", "연도"])
        XCTAssertEqual(table.alignments, [.leading, .center, .trailing])
        XCTAssertEqual(table.rows, [["**CroCo** · 2022", "a | b", "`x|y`"], ["DUSt3R", "", ""]])
        XCTAssertEqual(blocks[3], .line("After"))
        XCTAssertEqual(blocks[4...], [.line("a | b"), .line("---")], "dashes under a different number of cells are text")
        XCTAssertTrue(AnswerBlock.blocks("| only one |\nno dashes").allSatisfy { if case .line = $0 { true } else { false } })
    }

    /// Fenced code is kept as written (no table, quote or math in it; one still open runs to the end), quotes lose their
    /// marks, and numbered items and rules are told apart from text.
    func testCodeQuotesListsAndRules() throws {
        let text = """
        Code:
          ```swift
          let a = "$x$" | b |
          |---|---|

          ```
        > **Note** $y$
        > > - inside
        >
        After
        ~~~
        open $z$
        """
        let (masked, spans) = MathText.masked(text)
        let blocks = AnswerBlock.blocks(masked)
        XCTAssertEqual(blocks.count, 5)
        XCTAssertEqual(blocks[0], .line("Code:"))
        XCTAssertEqual(blocks[1], .code("let a = \"$x$\" | b |\n|---|---|"))
        guard case let .quote(quoted) = blocks[2] else { return XCTFail("a quote") }
        XCTAssertEqual(quoted.count, 2)
        XCTAssertEqual(MathText.unmasked(quoted[0], spans: spans), "**Note** $y$")
        XCTAssertEqual(quoted[1], "- inside")
        XCTAssertEqual(blocks[3], .line("After"))
        guard case let .code(open) = blocks[4] else { return XCTFail("code still open") }
        XCTAssertEqual(MathText.unmasked(open, spans: spans), "open $z$", "a formula in open code is shown as written")
        XCTAssertTrue(AnswerBlock.blocks("Use `x` and ``` in text").allSatisfy { if case .line = $0 { true } else { false } })

        XCTAssertEqual(AnswerText.numbered("12. 항목 $a$")?.number, "12.")
        XCTAssertEqual(AnswerText.numbered("3) third")?.text, "third")
        XCTAssertNil(AnswerText.numbered("2024.5 rose"))
        XCTAssertNil(AnswerText.numbered("1.5"))
        XCTAssertTrue(AnswerText.isRule("---"))
        XCTAssertTrue(AnswerText.isRule("* * *"))
        XCTAssertFalse(AnswerText.isRule("**bold**"))
        XCTAssertFalse(AnswerText.isRule("--"))
    }

    /// Bold the Markdown reader leaves as written before a Korean particle is bold.
    func testBoldBeforeAParticle() {
        let bold = AnswerText.inline("대표적인 예인 **VGGT(Visual Geometry)**는 `**code**` 예요.")
        XCTAssertEqual(String(bold.characters), "대표적인 예인 VGGT(Visual Geometry)는 **code** 예요.")
        let strong = bold.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
        XCTAssertEqual(strong.map { String(bold[$0.range].characters) }, ["VGGT(Visual Geometry)"])
    }

    private static func inked(_ image: UIImage) -> Bool {
        guard let picture = image.cgImage, let data = picture.dataProvider?.data, let bytes = CFDataGetBytePtr(data)
        else { return false }
        let alpha = picture.alphaInfo == .premultipliedFirst || picture.alphaInfo == .first ? 0 : 3
        for row in 0..<picture.height {
            for column in 0..<picture.width where bytes[row * picture.bytesPerRow + column * 4 + alpha] > 128 {
                return true
            }
        }
        return false
    }
}
