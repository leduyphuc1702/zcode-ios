import Foundation

/// Block structure of an assistant message, covering what the desktop transcript renders through
/// remark-gfm + remark-math: headings, paragraphs, quotes, ordered/bullet/task lists (nested), fenced code,
/// tables, thematic breaks, display math and standalone images. Inline syntax is left to `SelectableMessageText`.
indirect enum ChatMarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case blockquote([ChatMarkdownBlock])
    case list(ordered: Bool, start: Int, items: [ChatMarkdownListItem])
    case codeBlock(language: String, code: String)
    case table(ChatMarkdownTable)
    case rule
    case math(String)
    case images([ChatMarkdownImageRef])
}

struct ChatMarkdownListItem: Equatable {
    /// `nil` for a plain item, `true`/`false` for a GFM task item.
    var checked: Bool?
    var blocks: [ChatMarkdownBlock]
}

struct ChatMarkdownImageRef: Equatable {
    let alt: String
    let source: String
}

struct ChatMarkdownTable: Equatable {
    enum Alignment: Equatable { case leading, center, trailing }
    let header: [String]
    let alignments: [Alignment]
    let rows: [[String]]
}

enum ChatMarkdown {
    private final class Box { let blocks: [ChatMarkdownBlock]; init(_ b: [ChatMarkdownBlock]) { blocks = b } }

    /// Chat bodies re-evaluate every second while a task runs; parsing once per distinct text keeps that cheap.
    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 4_000_000
        return cache
    }()

    static func blocks(_ raw: String) -> [ChatMarkdownBlock] {
        let key = raw as NSString
        if let hit = cache.object(forKey: key) { return hit.blocks }
        let parsed = parse(raw)
        cache.setObject(Box(parsed), forKey: key, cost: raw.utf16.count)
        return parsed
    }

    static func parse(_ raw: String) -> [ChatMarkdownBlock] {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return parseLines(lines[...])
    }

    // MARK: - Blocks

    private static func parseLines(_ lines: ArraySlice<String>) -> [ChatMarkdownBlock] {
        var blocks: [ChatMarkdownBlock] = []
        var idx = lines.startIndex
        let end = lines.endIndex

        while idx < end {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { idx += 1; continue }

            if let fence = fenceOpening(line) {
                var code: [String] = []
                idx += 1
                while idx < end, !isFenceClose(lines[idx], fence: fence) {
                    code.append(dedent(lines[idx], by: fence.indent))
                    idx += 1
                }
                if idx < end { idx += 1 }
                blocks.append(.codeBlock(language: fence.language, code: code.joined(separator: "\n")))
                continue
            }

            if let math = displayMathOpening(trimmed) {
                if let closed = math.closedBody {
                    blocks.append(.math(closed))
                    idx += 1
                    continue
                }
                var body: [String] = math.firstLine.isEmpty ? [] : [math.firstLine]
                idx += 1
                while idx < end {
                    let t = lines[idx].trimmingCharacters(in: .whitespaces)
                    if let close = t.range(of: math.closer) {
                        let before = String(t[..<close.lowerBound])
                        if !before.isEmpty { body.append(before) }
                        idx += 1
                        break
                    }
                    body.append(t)
                    idx += 1
                }
                blocks.append(.math(body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)))
                continue
            }

            if let heading = atxHeading(trimmed) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                idx += 1
                continue
            }

            if isThematicBreak(trimmed) {
                blocks.append(.rule)
                idx += 1
                continue
            }

            if idx + 1 < end, let table = tableHeader(line, delimiter: lines[idx + 1]) {
                var rows: [[String]] = []
                idx += 2
                while idx < end {
                    let t = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard !t.isEmpty, t.contains("|") else { break }
                    var cells = splitRow(t)
                    if cells.count < table.header.count {
                        cells += Array(repeating: "", count: table.header.count - cells.count)
                    }
                    rows.append(Array(cells.prefix(table.header.count)))
                    idx += 1
                }
                blocks.append(.table(ChatMarkdownTable(header: table.header, alignments: table.alignments, rows: rows)))
                continue
            }

            if imageLine(trimmed) != nil {
                var items: [ChatMarkdownImageRef] = []
                while idx < end {
                    let t = lines[idx].trimmingCharacters(in: .whitespaces)
                    if t.isEmpty { idx += 1; continue }
                    guard let image = imageLine(t) else { break }
                    items.append(image)
                    idx += 1
                }
                blocks.append(.images(items))
                continue
            }

            if trimmed.hasPrefix(">") {
                var inner: [String] = []
                while idx < end {
                    let t = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(">") else { break }
                    var q = t.dropFirst()
                    if q.hasPrefix(" ") { q = q.dropFirst() }
                    inner.append(String(q))
                    idx += 1
                }
                blocks.append(.blockquote(parseLines(inner[...])))
                continue
            }

            if let marker = listMarker(line) {
                let (block, next) = parseList(lines, from: idx, first: marker)
                blocks.append(block)
                idx = next
                continue
            }

            var para: [String] = []
            while idx < end {
                let l = lines[idx]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty { break }
                if !para.isEmpty {
                    if let level = setextLevel(t) {
                        blocks.append(.heading(level: level, text: para.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")))
                        para = []
                        idx += 1
                        break
                    }
                    if interruptsParagraph(l, next: idx + 1 < end ? lines[idx + 1] : nil) { break }
                }
                para.append(l)
                idx += 1
            }
            if !para.isEmpty {
                blocks.append(.paragraph(para.joined(separator: "\n")))
            }
        }
        return blocks
    }

    private static func interruptsParagraph(_ line: String, next: String?) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix(">") || fenceOpening(line) != nil || displayMathOpening(t) != nil { return true }
        if atxHeading(t) != nil || isThematicBreak(t) || imageLine(t) != nil { return true }
        if let next, tableHeader(line, delimiter: next) != nil { return true }
        if let marker = listMarker(line) {
            // CommonMark: an ordered list only interrupts a paragraph when it starts at 1.
            return !marker.ordered || marker.number == 1
        }
        return false
    }

    // MARK: Lists

    struct ListMarker {
        let indent: Int
        let ordered: Bool
        let number: Int
        /// Column where the item's content starts.
        let contentColumn: Int
        let content: String
    }

    static func listMarker(_ line: String) -> ListMarker? {
        let indent = leadingColumns(line)
        let body = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = body.first else { return nil }
        if "-*+•".contains(first) {
            let rest = body.dropFirst()
            guard let space = rest.first, space == " " || space == "\t" else { return nil }
            let content = String(rest.drop(while: { $0 == " " || $0 == "\t" }))
            return ListMarker(indent: indent, ordered: false, number: 0, contentColumn: indent + 2, content: content)
        }
        let digits = body.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 9 else { return nil }
        let afterDigits = body.dropFirst(digits.count)
        guard let delim = afterDigits.first, delim == "." || delim == ")" else { return nil }
        let rest = afterDigits.dropFirst()
        guard let space = rest.first, space == " " || space == "\t" else { return nil }
        let content = String(rest.drop(while: { $0 == " " || $0 == "\t" }))
        return ListMarker(indent: indent, ordered: true, number: Int(digits) ?? 1,
                          contentColumn: indent + digits.count + 2, content: content)
    }

    private static func parseList(_ lines: ArraySlice<String>, from start: Int, first: ListMarker) -> (ChatMarkdownBlock, Int) {
        var items: [ChatMarkdownListItem] = []
        var idx = start
        let end = lines.endIndex

        while idx < end, let marker = listMarker(lines[idx]),
              marker.ordered == first.ordered, marker.indent < first.contentColumn, abs(marker.indent - first.indent) <= 3 {
            var inner: [String] = [marker.content]
            let childIndent = marker.contentColumn
            idx += 1
            var lastWasBlank = false
            while idx < end {
                let l = lines[idx]
                let t = l.trimmingCharacters(in: .whitespaces)
                if t.isEmpty {
                    // A blank line keeps the item open only if indented content follows.
                    var peek = idx + 1
                    while peek < end, lines[peek].trimmingCharacters(in: .whitespaces).isEmpty { peek += 1 }
                    guard peek < end, leadingColumns(lines[peek]) >= min(childIndent, first.indent + 2) else { break }
                    inner.append("")
                    idx += 1
                    lastWasBlank = true
                    continue
                }
                let column = leadingColumns(l)
                if column >= min(childIndent, first.indent + 2), column > first.indent {
                    inner.append(dedent(l, by: min(childIndent, column)))
                } else if !lastWasBlank, listMarker(l) == nil, !interruptsParagraph(l, next: idx + 1 < end ? lines[idx + 1] : nil) {
                    inner.append(t)
                } else {
                    break
                }
                lastWasBlank = false
                idx += 1
            }

            var checked: Bool?
            if let head = inner.first {
                for (prefix, value) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where head.hasPrefix(prefix) {
                    checked = value
                    inner[0] = String(head.dropFirst(prefix.count))
                }
            }
            items.append(ChatMarkdownListItem(checked: checked, blocks: parseLines(inner[...])))

            // Blank lines between sibling items.
            var peek = idx
            while peek < end, lines[peek].trimmingCharacters(in: .whitespaces).isEmpty { peek += 1 }
            if peek > idx, peek < end, let next = listMarker(lines[peek]), next.ordered == first.ordered,
               abs(next.indent - first.indent) <= 1 {
                idx = peek
            }
        }
        return (.list(ordered: first.ordered, start: first.number, items: items), idx)
    }

    // MARK: Leaf helpers

    private struct Fence { let char: Character; let length: Int; let indent: Int; let language: String }

    private static func fenceOpening(_ line: String) -> Fence? {
        let indent = leadingColumns(line)
        let body = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let char = body.first, char == "`" || char == "~" else { return nil }
        let run = body.prefix(while: { $0 == char })
        guard run.count >= 3 else { return nil }
        let info = body.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
        if char == "`", info.contains("`") { return nil }
        let language = info.split(separator: " ").first.map(String.init) ?? ""
        return Fence(char: char, length: run.count, indent: indent, language: language)
    }

    private static func isFenceClose(_ line: String, fence: Fence) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        let run = t.prefix(while: { $0 == fence.char })
        return run.count >= fence.length && run.count == t.count
    }

    private struct MathOpening { let closer: String; let firstLine: String; let closedBody: String? }

    private static func displayMathOpening(_ trimmed: String) -> MathOpening? {
        for (open, close) in [("$$", "$$"), ("\\[", "\\]")] where trimmed.hasPrefix(open) {
            let rest = String(trimmed.dropFirst(open.count))
            if let closeRange = rest.range(of: close) {
                let tail = rest[closeRange.upperBound...].trimmingCharacters(in: .whitespaces)
                guard tail.isEmpty else { return nil }
                return MathOpening(closer: close, firstLine: "", closedBody: String(rest[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespaces))
            }
            return MathOpening(closer: close, firstLine: rest.trimmingCharacters(in: .whitespaces), closedBody: nil)
        }
        return nil
    }

    private static func atxHeading(_ trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix(while: { $0 == "#" })
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        // Optional closing sequence: `## Title ##`.
        if let range = text.range(of: #"\s+#+$"#, options: .regularExpression) {
            text = String(text[..<range.lowerBound])
        } else if text.allSatisfy({ $0 == "#" }) {
            text = ""
        }
        return (hashes.count, text)
    }

    private static func setextLevel(_ trimmed: String) -> Int? {
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
        if trimmed.count >= 2, trimmed.allSatisfy({ $0 == "-" }) { return 2 }
        return nil
    }

    static func isThematicBreak(_ trimmed: String) -> Bool {
        guard let first = trimmed.first, "-*_".contains(first) else { return false }
        let compact = trimmed.filter { $0 != " " && $0 != "\t" }
        return compact.count >= 3 && compact.allSatisfy { $0 == first }
    }

    // MARK: Tables

    private static func tableHeader(_ line: String, delimiter: String) -> (header: [String], alignments: [ChatMarkdownTable.Alignment])? {
        let headerLine = line.trimmingCharacters(in: .whitespaces)
        guard headerLine.contains("|") else { return nil }
        let delim = delimiter.trimmingCharacters(in: .whitespaces)
        guard delim.contains("-"), delim.allSatisfy({ "|-: \t".contains($0) }) else { return nil }
        let specs = splitRow(delim)
        var alignments: [ChatMarkdownTable.Alignment] = []
        for spec in specs {
            let s = spec.trimmingCharacters(in: .whitespaces)
            guard s.filter({ $0 == "-" }).count >= 1, s.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
            let left = s.hasPrefix(":"), right = s.hasSuffix(":")
            alignments.append(left && right ? .center : (right ? .trailing : .leading))
        }
        let header = splitRow(headerLine)
        guard header.count == alignments.count, !header.isEmpty else { return nil }
        // A row of a single cell needs explicit pipes, otherwise any `a | b` prose line would qualify.
        if header.count == 1, !(headerLine.hasPrefix("|") && headerLine.hasSuffix("|")) { return nil }
        return (header, alignments)
    }

    /// Splits `| a | b |` into cells, honouring `\|` escapes and pipes inside code spans.
    static func splitRow(_ row: String) -> [String] {
        var s = Substring(row.trimmingCharacters(in: .whitespaces))
        if s.hasPrefix("|") { s = s.dropFirst() }
        if s.hasSuffix("|"), !s.hasSuffix("\\|") { s = s.dropLast() }
        var cells: [String] = []
        var current = ""
        var inCode = false
        var iterator = s.makeIterator()
        while let ch = iterator.next() {
            if ch == "\\" {
                if let next = iterator.next() {
                    if next == "|" { current.append("|") } else { current.append(ch); current.append(next) }
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "`" { inCode.toggle() }
            if ch == "|", !inCode {
                cells.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        cells.append(current)
        return cells.map { cell in
            cell.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        }
    }

    // MARK: Images

    /// A line holding only `![alt](source)` renders as an image, like the desktop's standalone image paragraphs.
    static func imageLine(_ line: String) -> ChatMarkdownImageRef? {
        guard line.hasPrefix("!["), line.hasSuffix(")"), let close = line.range(of: "](") else { return nil }
        let alt = String(line[line.index(line.startIndex, offsetBy: 2)..<close.lowerBound])
        var source = String(line[close.upperBound..<line.index(before: line.endIndex)]).trimmingCharacters(in: .whitespaces)
        if let titleStart = source.range(of: " \"", options: .backwards), source.hasSuffix("\"") {
            source = String(source[..<titleStart.lowerBound])
        }
        if source.hasPrefix("<"), source.hasSuffix(">") { source = String(source.dropFirst().dropLast()) }
        guard !alt.contains("]"), !source.isEmpty, !source.contains("\n") else { return nil }
        return ChatMarkdownImageRef(alt: alt, source: source)
    }

    // MARK: Whitespace

    private static func leadingColumns(_ line: String) -> Int {
        var columns = 0
        for ch in line {
            if ch == " " { columns += 1 } else if ch == "\t" { columns += 4 - columns % 4 } else { break }
        }
        return columns
    }

    private static func dedent(_ line: String, by columns: Int) -> String {
        var removed = 0
        var idx = line.startIndex
        while idx < line.endIndex, removed < columns {
            let ch = line[idx]
            if ch == " " { removed += 1 } else if ch == "\t" { removed += 4 - removed % 4 } else { break }
            idx = line.index(after: idx)
        }
        return String(line[idx...])
    }
}
