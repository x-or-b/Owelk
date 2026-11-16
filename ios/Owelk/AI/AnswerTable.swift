import SwiftUI

/// A Markdown table in an answer or a note (GitHub's pipes: a head row, a row of dashes with optional colons for
/// the alignment, then the rows), as the desktop shows them.
struct AnswerTable: Equatable {
    enum Alignment: Equatable {
        case leading, center, trailing
    }

    let head: [String]
    let alignments: [Alignment]
    let rows: [[String]]

    /// A row's cells: split at pipes (not `\|`, not in `code`), the pipes at either end dropped.
    static func cells(_ line: String) -> [String] {
        var text = Substring(line.trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("|") { text = text.dropFirst() }
        if text.hasSuffix("|"), !text.hasSuffix("\\|") { text = text.dropLast() }
        var cells: [String] = []
        var cell = ""
        var code = false
        var escaped = false
        for character in text {
            if escaped {
                // \| is a pipe in the cell; other escapes are left for the Markdown.
                if character != "|" { cell.append("\\") }
                cell.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|", !code {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                if character == "`" { code.toggle() }
                cell.append(character)
            }
        }
        if escaped { cell.append("\\") }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }

    /// The alignments a row of dashes sets (`:--`, `:-:`, `--:`), or nil when the line is not one.
    static func alignments(_ line: String) -> [Alignment]? {
        guard line.contains("|") || line.contains("-") else { return nil }
        var alignments: [Alignment] = []
        for cell in cells(line) {
            let left = cell.hasPrefix(":"), right = cell.hasSuffix(":")
            let dashes = cell.drop { $0 == ":" }.reversed().drop { $0 == ":" }
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            alignments.append(left && right ? .center : right ? .trailing : .leading)
        }
        return alignments
    }

    /// A table starting with these lines (its head, the dashes, the rows that follow), and how many lines it takes.
    static func starting(_ lines: ArraySlice<String>) -> (table: AnswerTable, count: Int)? {
        guard lines.count >= 2, let first = lines.first, first.contains("|"),
              let alignments = alignments(lines[lines.startIndex + 1]) else { return nil }
        let head = cells(first)
        guard head.count == alignments.count else { return nil }
        var rows: [[String]] = []
        var index = lines.startIndex + 2
        while index < lines.endIndex, lines[index].contains("|"),
              !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
            // Each row as wide as the head: short rows filled, long ones cut.
            let row = cells(lines[index])
            rows.append(Array((row + Array(repeating: "", count: max(0, head.count - row.count))).prefix(head.count)))
            index += 1
        }
        return (AnswerTable(head: head, alignments: alignments, rows: rows), index - lines.startIndex)
    }
}

/// An answer's pieces: lines of text, tables, code and quotes.
enum AnswerBlock: Equatable {
    case line(String)
    case table(AnswerTable)
    /// Fenced code (``` or ~~~), as written.
    case code(String)
    /// Lines quoted with `>`, their marks taken off.
    case quote([String])

    /// The text's lines (blank ones between paragraphs only), with its tables, code and quotes gathered.
    static func blocks(_ text: String) -> [AnswerBlock] {
        let lines = text.components(separatedBy: "\n")
        var blocks: [AnswerBlock] = []
        var plain: [String] = []
        func flush() {
            blocks += AnswerText.lines(plain.joined(separator: "\n")).map(AnswerBlock.line)
            plain = []
        }
        var index = 0
        while index < lines.count {
            if let (code, count) = fenced(lines[index...]) {
                flush()
                blocks.append(.code(code))
                index += count
            } else if let (quoted, count) = quoted(lines[index...]) {
                flush()
                blocks.append(.quote(quoted))
                index += count
            } else if let (table, count) = AnswerTable.starting(lines[index...]) {
                flush()
                blocks.append(.table(table))
                index += count
            } else {
                plain.append(lines[index])
                index += 1
            }
        }
        flush()
        // No blank line kept at either end.
        while case .line("") = blocks.last { blocks.removeLast() }
        return blocks
    }

    /// Code fenced from these lines on (three or more ``` or ~~~, closed by as many; an answer still coming in, or
    /// one cut off, leaves it open to the end), with the fence's indent taken off its lines; and how many lines.
    static func fenced(_ lines: ArraySlice<String>) -> (code: String, count: Int)? {
        guard let first = lines.first else { return nil }
        let indent = first.prefix { $0 == " " }.count
        let opening = first.dropFirst(indent)
        guard let mark = opening.first, mark == "`" || mark == "~" else { return nil }
        let length = opening.prefix { $0 == mark }.count
        // A ``` fence's language may not have a backtick (that is code in the line).
        guard length >= 3, mark == "~" || !opening.dropFirst(length).contains("`") else { return nil }
        var code: [String] = []
        var index = lines.startIndex + 1
        while index < lines.endIndex {
            let line = lines[index]
            index += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.count >= length, trimmed.allSatisfy({ $0 == mark }) { break }
            code.append(String(line.dropFirst(min(indent, line.prefix { $0 == " " }.count))))
        }
        while code.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { code.removeLast() }
        return (code.joined(separator: "\n"), index - lines.startIndex)
    }

    /// The lines quoted with `>` from these lines on (a quote in a quote read as one), and how many lines.
    static func quoted(_ lines: ArraySlice<String>) -> (lines: [String], count: Int)? {
        var quoted: [String] = []
        var index = lines.startIndex
        while index < lines.endIndex {
            var rest = Substring(lines[index])
            let indent = rest.prefix { $0 == " " }.count
            rest = rest.dropFirst(indent)
            guard indent <= 3, rest.first == ">" else { break }
            while rest.first == ">" {
                rest = rest.dropFirst()
                if rest.first == " " { rest = rest.dropFirst() }
            }
            quoted.append(String(rest))
            index += 1
        }
        guard !quoted.isEmpty else { return nil }
        var inner = AnswerText.lines(quoted.joined(separator: "\n"))
        while inner.last == "" { inner.removeLast() }
        return (inner, index - lines.startIndex)
    }
}

/// A table drawn as a grid: the head in bold, rows ruled apart, cells wrapping within a share of the column (the
/// whole table scrolled sideways when it is still wider than the column).
struct AnswerTableView: View {
    let table: AnswerTable
    let spans: [MathText.Span]
    let width: CGFloat

    var body: some View {
        let size = UIFont.preferredFont(forTextStyle: .callout).pointSize
        // Each cell wraps at its share of the column, but not narrower than words can be read in.
        let share = max(140, ((width > 0 ? width : 640) - 2) / CGFloat(max(1, table.head.count)) - 20)
        ViewThatFits(in: .horizontal) {
            grid(size: size, share: share, scrolled: false)
            ScrollView(.horizontal, showsIndicators: false) { grid(size: size, share: share, scrolled: true) }
        }
        .padding(.vertical, 4)
    }

    /// Scrolled sideways, the grid is measured with no width to keep to: its cells then take their share exactly, so
    /// they are measured wrapped as they are drawn (rows would otherwise be measured one line high, and overlap).
    @MainActor
    private func grid(size: CGFloat, share: CGFloat, scrolled: Bool) -> some View {
        let columns = table.head.count
        return Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(0..<columns, id: \.self) { column in
                    cell(table.head[column], column: column, size: size, share: share, scrolled: scrolled)
                        .fontWeight(.semibold)
                        .gridColumnAlignment(Self.alignment(table.alignments[column]))
                }
            }
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                Divider()
                GridRow {
                    ForEach(0..<columns, id: \.self) { column in
                        cell(row[column], column: column, size: size, share: share, scrolled: scrolled)
                    }
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(uiColor: .separator)))
    }

    @MainActor
    private func cell(_ text: String, column: Int, size: CGFloat, share: CGFloat, scrolled: Bool) -> some View {
        let alignment = Alignment(horizontal: Self.alignment(table.alignments[column]), vertical: .top)
        return MathText.text(AnswerText.inline(text), spans: spans, size: size)
            .font(.callout)
            .multilineTextAlignment(Self.textAlignment(table.alignments[column]))
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: scrolled ? share : nil, alignment: alignment)
            .frame(maxWidth: share, alignment: alignment)
            .padding(.horizontal, 10).padding(.vertical, 7)
    }

    private static func alignment(_ alignment: AnswerTable.Alignment) -> HorizontalAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private static func textAlignment(_ alignment: AnswerTable.Alignment) -> TextAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}
