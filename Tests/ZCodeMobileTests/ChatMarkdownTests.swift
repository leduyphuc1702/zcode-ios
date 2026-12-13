import XCTest
@testable import ZCodeMobile

final class ChatMarkdownTests: XCTestCase {
    func testTableWithAlignmentEscapesAndShortRows() {
        let md = """
        Lịch trình:

        | # | Bước | Ai làm | Xong lúc |
        |---|:---|:---:|---:|
        | 1 | Dựng lại corpus | máy | ~12:45 |
        | 2 | **Anh gắn nhãn** a\\|b `x|y` | anh |
        Sau bảng.
        """
        let blocks = ChatMarkdown.parse(md)
        XCTAssertEqual(blocks.count, 3)
        guard case .table(let table) = blocks[1] else { return XCTFail("expected table, got \(blocks)") }
        XCTAssertEqual(table.header, ["#", "Bước", "Ai làm", "Xong lúc"])
        XCTAssertEqual(table.alignments, [.leading, .leading, .center, .trailing])
        XCTAssertEqual(table.rows.count, 2)
        XCTAssertEqual(table.rows[1], ["2", "**Anh gắn nhãn** a|b `x|y`", "anh", ""])
        XCTAssertEqual(blocks[2], .paragraph("Sau bảng."))
    }

    func testTableInterruptsParagraphAndBreaksBecomeNewlines() {
        let blocks = ChatMarkdown.parse("Intro line\n| a | b |\n| - | - |\n| x<br>y | z |")
        XCTAssertEqual(blocks.first, .paragraph("Intro line"))
        guard case .table(let table) = blocks.last else { return XCTFail("\(blocks)") }
        XCTAssertEqual(table.rows, [["x\ny", "z"]])
    }

    func testPipeProseIsNotATable() {
        let blocks = ChatMarkdown.parse("a | b\nnext line")
        XCTAssertEqual(blocks, [.paragraph("a | b\nnext line")])
    }

    func testHeadingsRulesAndSetext() {
        let blocks = ChatMarkdown.parse("# Title #\n\nText\n\n---\n\nSub\n===\n#### Small\n#hashtag")
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Title"),
            .paragraph("Text"),
            .rule,
            .heading(level: 1, text: "Sub"),
            .heading(level: 4, text: "Small"),
            .paragraph("#hashtag")
        ])
    }

    func testOrderedNestedAndTaskLists() {
        let md = """
        1. First
           - child a
           - child b
        2. Second
           continued

        3. Third
        - [ ] todo
        - [x] done
        """
        let blocks = ChatMarkdown.parse(md)
        XCTAssertEqual(blocks.count, 2)
        guard case .list(true, 1, let items) = blocks[0] else { return XCTFail("\(blocks)") }
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0].blocks, [
            .paragraph("First"),
            .list(ordered: false, start: 0, items: [
                ChatMarkdownListItem(checked: nil, blocks: [.paragraph("child a")]),
                ChatMarkdownListItem(checked: nil, blocks: [.paragraph("child b")])
            ])
        ])
        XCTAssertEqual(items[1].blocks, [.paragraph("Second\ncontinued")])
        XCTAssertEqual(items[2].blocks, [.paragraph("Third")])
        guard case .list(false, _, let tasks) = blocks[1] else { return XCTFail("\(blocks)") }
        XCTAssertEqual(tasks.map(\.checked), [false, true])
        XCTAssertEqual(tasks[1].blocks, [.paragraph("done")])
    }

    func testOrderedListStartsAtGivenNumberAndOnlyOneInterruptsParagraph() {
        XCTAssertEqual(ChatMarkdown.parse("Year\n2024. was long"), [.paragraph("Year\n2024. was long")])
        guard case .list(true, 4, _) = ChatMarkdown.parse("4) four\n5) five").first else { return XCTFail() }
    }

    func testFencedCodeKeepsLanguageAndContent() {
        let blocks = ChatMarkdown.parse("~~~swift\nlet a = 1\n| not | table |\n~~~\n````\n```\n````")
        XCTAssertEqual(blocks, [
            .codeBlock(language: "swift", code: "let a = 1\n| not | table |"),
            .codeBlock(language: "", code: "```")
        ])
    }

    func testCodeInsideListItem() {
        guard case .list(_, _, let items) = ChatMarkdown.parse("- run:\n  ```sh\n  make\n  ```").first else { return XCTFail() }
        XCTAssertEqual(items[0].blocks, [.paragraph("run:"), .codeBlock(language: "sh", code: "make")])
    }

    func testBlockquoteHoldsNestedBlocks() {
        XCTAssertEqual(ChatMarkdown.parse("> ## Note\n> - a\n> - b"), [
            .blockquote([
                .heading(level: 2, text: "Note"),
                .list(ordered: false, start: 0, items: [
                    ChatMarkdownListItem(checked: nil, blocks: [.paragraph("a")]),
                    ChatMarkdownListItem(checked: nil, blocks: [.paragraph("b")])
                ])
            ])
        ])
    }

    func testDisplayMathBlocks() {
        XCTAssertEqual(ChatMarkdown.parse("$$E = mc^2$$"), [.math("E = mc^2")])
        XCTAssertEqual(ChatMarkdown.parse("Before\n$$\n\\frac{a}{b}\n$$\nAfter"),
                       [.paragraph("Before"), .math("\\frac{a}{b}"), .paragraph("After")])
        XCTAssertEqual(ChatMarkdown.parse("\\[x^2\\]"), [.math("x^2")])
    }

    func testThematicBreakIsNotAList() {
        XCTAssertEqual(ChatMarkdown.parse("* * *\n- item"), [
            .rule,
            .list(ordered: false, start: 0, items: [ChatMarkdownListItem(checked: nil, blocks: [.paragraph("item")])])
        ])
    }
}

final class ChatMathTests: XCTestCase {
    func testCommonExpressions() {
        XCTAssertEqual(ChatMath.unicode("E = mc^2"), "E = mc²")
        XCTAssertEqual(ChatMath.unicode("x_{i+1} \\le \\alpha"), "xᵢ₊₁ ≤ α")
        XCTAssertEqual(ChatMath.unicode("\\frac{a+b}{2}"), "(a+b)/2")
        XCTAssertEqual(ChatMath.unicode("\\sqrt{x}"), "√x")
        XCTAssertEqual(ChatMath.unicode("\\sum_{i=1}^{n} i"), "∑ᵢ₌₁ⁿ i")
        XCTAssertEqual(ChatMath.unicode("\\mathbb{R}^n"), "ℝⁿ")
        XCTAssertEqual(ChatMath.unicode("\\text{loss} = -\\log p"), "loss = −log p")
        XCTAssertEqual(ChatMath.unicode("\\left( x \\right)"), "( x )")
        XCTAssertEqual(ChatMath.unicode("x^{(k)}_{\\theta}"), "x⁽ᵏ⁾θ".replacingOccurrences(of: "θ", with: "_θ"))
    }

    func testInlineMathInMarkdown() {
        XCTAssertEqual(ChatMath.replacingInlineMath(in: "so $a^2 + b^2$ holds"), "so a² + b² holds")
        XCTAssertEqual(ChatMath.replacingInlineMath(in: "rate \\(\\alpha\\) here"), "rate α here")
        XCTAssertEqual(ChatMath.replacingInlineMath(in: "from $5 to $10."), "from $5 to $10.")
        XCTAssertEqual(ChatMath.replacingInlineMath(in: "costs $5-$10 each"), "costs $5-$10 each")
        XCTAssertEqual(ChatMath.replacingInlineMath(in: "keep `$x$` literal"), "keep `$x$` literal")
        XCTAssertEqual(ChatMath.replacingInlineMath(in: "x $a_1$"), "x a₁")
        XCTAssertEqual(ChatMath.replacingInlineMath(in: "$x_{ab}$"), "x\\_(ab)")
    }
}
