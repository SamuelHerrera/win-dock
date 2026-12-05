import SwiftUI

/// Block-level Markdown for chat and session messages: headings, paragraphs, lists, tables, code blocks,
/// quotes and rules. Inline styling (bold, italic, `code`, links) comes from Foundation's Markdown parser.
struct MarkdownView: View {
    let text: String
    var fontSize: CGFloat = 12.5

    var body: some View {
        let blocks = MarkdownBlock.parse(text)
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(.system(size: fontSize + (level <= 1 ? 3 : level == 2 ? 2 : 0.5), weight: .bold))
                .padding(.top, 2)
        case .paragraph(let text):
            Text(Self.inline(text))
                .font(.system(size: fontSize))
                .fixedSize(horizontal: false, vertical: true)
        case .list(let items):
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(item.marker)
                            .font(.system(size: fontSize, weight: item.ordered ? .regular : .bold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 10, alignment: .trailing)
                        Text(Self.inline(item.text))
                            .font(.system(size: fontSize))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.indent) * 14)
                }
            }
        case .code(let code):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: fontSize - 1.5, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
        case .table(let header, let rows):
            MarkdownTable(header: header, rows: rows, fontSize: fontSize - 1)
        case .quote(let text):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1).fill(Color.secondary.opacity(0.5)).frame(width: 3)
                Text(Self.inline(text))
                    .font(.system(size: fontSize))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .rule:
            Divider().padding(.vertical, 2)
        }
    }

    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// A table that fits the width it's given: columns share it by how much text they hold, and cells wrap.
struct MarkdownTable: View {
    let header: [String]
    let rows: [[String]]
    let fontSize: CGFloat

    var body: some View {
        let columns = max(header.count, rows.map(\.count).max() ?? 0)
        let all = [header] + rows
        let weights = (0..<columns).map { index -> CGFloat in
            CGFloat(min(max(all.map { cell($0, index).count }.max() ?? 1, 4), 40))
        }
        // Never narrower than the column's longest word, so words don't break in the middle.
        let minWidths = (0..<columns).map { index -> CGFloat in
            let word = all.flatMap { cell($0, index).split(separator: " ") }.map(\.count).max() ?? 1
            return CGFloat(min(word, 18)) * fontSize * 0.62 + 2
        }
        VStack(alignment: .leading, spacing: 0) {
            TableRowLayout(weights: weights, minWidths: minWidths, spacing: 10) {
                ForEach(0..<columns, id: \.self) { index in
                    Text(MarkdownView.inline(cell(header, index)))
                        .font(.system(size: fontSize, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 6)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Divider().opacity(0.6)
                TableRowLayout(weights: weights, minWidths: minWidths, spacing: 10) {
                    ForEach(0..<columns, id: \.self) { index in
                        Text(MarkdownView.inline(cell(row, index)))
                            .font(.system(size: fontSize))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 5)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.10)))
    }

    private func cell(_ row: [String], _ index: Int) -> String {
        index < row.count ? row[index] : ""
    }
}

/// One table row: each cell gets a share of the width by its column's weight, and the row is as tall as
/// its tallest cell.
struct TableRowLayout: Layout {
    let weights: [CGFloat]
    let minWidths: [CGFloat]
    let spacing: CGFloat

    /// Each column gets its minimum, then the rest of the width by weight. If even the minimums don't fit,
    /// they shrink together.
    private func widths(_ total: CGFloat, count: Int) -> [CGFloat] {
        func pad(_ values: [CGFloat], _ fill: CGFloat) -> [CGFloat] {
            Array(values.prefix(count)) + Array(repeating: fill, count: max(0, count - values.count))
        }
        let weights = pad(self.weights, 4)
        let mins = pad(minWidths, 20)
        let available = max(total - spacing * CGFloat(max(count - 1, 0)), 0)
        let minSum = mins.reduce(0, +)
        guard minSum < available else {
            return mins.map { available * $0 / max(minSum, 1) }
        }
        let extra = available - minSum
        let weightSum = max(weights.reduce(0, +), 1)
        return zip(mins, weights).map { $0 + extra * $1 / weightSum }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let total = proposal.width ?? 320
        let widths = widths(total, count: subviews.count)
        let height = zip(subviews, widths).map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }
            .max() ?? 0
        return CGSize(width: total, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths(bounds.width, count: subviews.count)) {
            subview.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: width, height: nil))
            x += width + spacing
        }
    }
}

enum MarkdownBlock: Equatable {
    struct Item: Equatable {
        var marker: String
        var ordered: Bool
        var indent: Int
        var text: String
    }

    case heading(Int, String)
    case paragraph(String)
    case list([Item])
    case code(String)
    case table([String], [[String]])
    case quote(String)
    case rule

    static func parse(_ text: String) -> [MarkdownBlock] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var items: [Item] = []
        var quote: [String] = []
        var index = 0

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
            if !items.isEmpty { blocks.append(.list(items)); items = [] }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))); quote = [] }
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fence = String(trimmed.prefix(3))
                var code: [String] = []
                index += 1
                while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[index])
                    index += 1
                }
                blocks.append(.code(code.joined(separator: "\n")))
                index += 1
                continue
            }
            if trimmed.hasPrefix("|"), index + 1 < lines.count, isTableSeparator(lines[index + 1]) {
                flush()
                let header = cells(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    rows.append(cells(lines[index].trimmingCharacters(in: .whitespaces)))
                    index += 1
                }
                blocks.append(.table(header, rows))
                continue
            }
            if trimmed.isEmpty {
                flush()
                index += 1
                continue
            }
            if let level = headingLevel(trimmed) {
                flush()
                blocks.append(.heading(level, String(trimmed.dropFirst(level)).trimmingCharacters(in: .whitespaces)))
                index += 1
                continue
            }
            if isRule(trimmed) {
                flush()
                blocks.append(.rule)
                index += 1
                continue
            }
            if trimmed.hasPrefix(">") {
                if !paragraph.isEmpty || !items.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                index += 1
                continue
            }
            if let item = listItem(line) {
                if !paragraph.isEmpty || !quote.isEmpty { flush() }
                items.append(item)
                index += 1
                continue
            }
            if !items.isEmpty, line.hasPrefix("  ") {
                // A wrapped list item continues on an indented line.
                items[items.count - 1].text += " " + trimmed
                index += 1
                continue
            }
            if !items.isEmpty || !quote.isEmpty { flush() }
            paragraph.append(line)
            index += 1
        }
        flush()
        return blocks
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.count > hashes,
              line[line.index(line.startIndex, offsetBy: hashes)] == " " else { return nil }
        return hashes
    }

    private static func isRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func listItem(_ line: String) -> Item? {
        let leading = line.prefix { $0 == " " || $0 == "\t" }
        let indent = leading.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
        let rest = line.dropFirst(leading.count)
        if let first = rest.first, "-*+".contains(first), rest.dropFirst().first == " " {
            return Item(marker: "•", ordered: false, indent: indent,
                        text: String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        }
        let digits = rest.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3 {
            let after = rest.dropFirst(digits.count)
            if let mark = after.first, mark == "." || mark == ")", after.dropFirst().first == " " {
                return Item(marker: "\(digits).", ordered: true, indent: indent,
                            text: String(after.dropFirst(2)).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") || trimmed.hasPrefix("-") || trimmed.hasPrefix(":") else {
            return false
        }
        return trimmed.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ line: String) -> [String] {
        var inner = line
        if inner.hasPrefix("|") { inner.removeFirst() }
        if inner.hasSuffix("|") { inner.removeLast() }
        // "\\|" is a pipe inside a cell, not a column break.
        let placeholder = "\u{1F}"
        return inner.replacingOccurrences(of: "\\|", with: placeholder)
            .components(separatedBy: "|")
            .map { $0.replacingOccurrences(of: placeholder, with: "|").trimmingCharacters(in: .whitespaces) }
    }
}
