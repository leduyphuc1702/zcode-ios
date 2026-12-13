import Foundation

/// TeX → Unicode for chat math. The desktop typesets `$…$` / `$$…$$` with KaTeX; without a web view the
/// mobile client writes the same expressions with Unicode symbols, super/subscripts and `a/b` fractions.
enum ChatMath {
    static func unicode(_ tex: String) -> String {
        var parser = Parser(Array(tex))
        let out = parser.parseSequence(until: nil)
        return out
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Replaces inline `$…$` and `\(…\)` spans outside code spans with their Unicode form, escaped for markdown.
    /// Pandoc's rule keeps prices literal: the opening `$` must be followed by a non-space, the closing `$`
    /// preceded by a non-space and not followed by a digit.
    static func replacingInlineMath(in markdown: String) -> String {
        guard markdown.contains("$") || markdown.contains("\\(") else { return markdown }
        let chars = Array(markdown)
        var out = ""
        var i = 0
        var codeRun = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "`" {
                var run = 0
                while i + run < chars.count, chars[i + run] == "`" { run += 1 }
                if codeRun == 0 { codeRun = run } else if codeRun == run { codeRun = 0 }
                out.append(String(repeating: "`", count: run))
                i += run
                continue
            }
            if codeRun > 0 { out.append(ch); i += 1; continue }
            if ch == "\\", i + 1 < chars.count {
                if chars[i + 1] == "(", let close = find(chars, "\\)", from: i + 2) {
                    out += escapeMarkdown(unicode(String(chars[(i + 2)..<close])))
                    i = close + 2
                    continue
                }
                out.append(ch)
                out.append(chars[i + 1])
                i += 2
                continue
            }
            if ch == "$" {
                let display = i + 1 < chars.count && chars[i + 1] == "$"
                let open = display ? 2 : 1
                if let close = closingDollar(chars, from: i + open, display: display) {
                    out += escapeMarkdown(unicode(String(chars[(i + open)..<close])))
                    i = close + open
                    continue
                }
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    private static func closingDollar(_ chars: [Character], from start: Int, display: Bool) -> Int? {
        guard start < chars.count, !chars[start].isWhitespace else { return nil }
        var j = start
        while j < chars.count {
            let c = chars[j]
            if c == "\n" { return nil }
            if c == "\\" { j += 2; continue }
            if c == "$" {
                if display {
                    if j + 1 < chars.count, chars[j + 1] == "$", j > start { return j }
                    return nil
                }
                guard j > start, !chars[j - 1].isWhitespace else { return nil }
                if j + 1 < chars.count, chars[j + 1].isNumber { return nil }
                return j
            }
            j += 1
        }
        return nil
    }

    /// First `needle` on the same line at or after `start`.
    private static func find(_ chars: [Character], _ needle: String, from start: Int) -> Int? {
        let n = Array(needle)
        var j = start
        while j + n.count <= chars.count {
            if chars[j] == "\n" { return nil }
            if Array(chars[j..<(j + n.count)]) == n { return j }
            j += 1
        }
        return nil
    }

    private static func escapeMarkdown(_ text: String) -> String {
        var out = ""
        for ch in text {
            if "\\`*_[]<>#~|".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    // MARK: - Parser

    private struct Parser {
        let chars: [Character]
        var pos = 0

        init(_ chars: [Character]) { self.chars = chars }

        mutating func parseSequence(until terminator: Character?) -> String {
            var out = ""
            while pos < chars.count {
                let ch = chars[pos]
                if let terminator, ch == terminator { pos += 1; return out }
                switch ch {
                case "\\":
                    out += parseCommand()
                case "^":
                    pos += 1
                    out += ChatMath.script(parseArgument(), map: ChatMath.superscripts, marker: "^")
                case "_":
                    pos += 1
                    out += ChatMath.script(parseArgument(), map: ChatMath.subscripts, marker: "_")
                case "{":
                    pos += 1
                    out += parseSequence(until: "}")
                case "}":
                    pos += 1
                case "&":
                    pos += 1
                    out += " "
                case "~":
                    pos += 1
                    out += " "
                case "'":
                    pos += 1
                    out += "′"
                case "-":
                    pos += 1
                    out += "−"
                case "*":
                    pos += 1
                    out += "∗"
                default:
                    pos += 1
                    out.append(ch)
                }
            }
            return out
        }

        /// One argument: a `{group}`, a command, or a single character.
        mutating func parseArgument() -> String {
            while pos < chars.count, chars[pos] == " " { pos += 1 }
            guard pos < chars.count else { return "" }
            let ch = chars[pos]
            if ch == "{" {
                pos += 1
                return parseSequence(until: "}")
            }
            if ch == "\\" { return parseCommand() }
            pos += 1
            return String(ch)
        }

        mutating func rawGroup() -> String {
            while pos < chars.count, chars[pos] == " " { pos += 1 }
            guard pos < chars.count, chars[pos] == "{" else { return parseArgument() }
            pos += 1
            var depth = 1
            var out = ""
            while pos < chars.count {
                let ch = chars[pos]
                pos += 1
                if ch == "{" { depth += 1 } else if ch == "}" { depth -= 1; if depth == 0 { break } }
                out.append(ch)
            }
            return out
        }

        mutating func optionalBracket() -> String? {
            guard pos < chars.count, chars[pos] == "[" else { return nil }
            pos += 1
            return parseSequence(until: "]")
        }

        mutating func parseCommand() -> String {
            pos += 1
            guard pos < chars.count else { return "" }
            let first = chars[pos]
            guard first.isLetter else {
                pos += 1
                switch first {
                case "\\": return "\n"
                case ",", ":", ";", " ": return " "
                case "!": return ""
                case "{", "}", "_", "%", "$", "#", "&", "|":
                    return first == "|" ? "‖" : String(first)
                default: return String(first)
                }
            }
            var name = ""
            while pos < chars.count, chars[pos].isLetter { name.append(chars[pos]); pos += 1 }

            switch name {
            case "frac", "dfrac", "tfrac", "cfrac":
                let numerator = parseArgument()
                let denominator = parseArgument()
                return "\(ChatMath.grouped(numerator))/\(ChatMath.grouped(denominator))"
            case "binom":
                let n = parseArgument(), k = parseArgument()
                return "C(\(n), \(k))"
            case "sqrt":
                let degree = optionalBracket()
                let radicand = parseArgument()
                let root = degree.map { ChatMath.script($0, map: ChatMath.superscripts, marker: "") } ?? ""
                return root + "√" + ChatMath.grouped(radicand)
            case "text", "textrm", "textit", "textbf", "texttt", "mbox":
                return rawGroup()
            case "mathrm", "mathbf", "mathit", "mathsf", "mathtt", "boldsymbol", "bm", "operatorname", "mathcal", "mathscr", "mathfrak":
                return parseArgument()
            case "mathbb":
                return String(parseArgument().map { ChatMath.doubleStruck[$0] ?? $0 })
            case "hat", "widehat": return ChatMath.combining(parseArgument(), "\u{0302}")
            case "bar", "overline": return ChatMath.combining(parseArgument(), "\u{0305}")
            case "vec", "overrightarrow": return ChatMath.combining(parseArgument(), "\u{20D7}")
            case "tilde", "widetilde": return ChatMath.combining(parseArgument(), "\u{0303}")
            case "dot": return ChatMath.combining(parseArgument(), "\u{0307}")
            case "ddot": return ChatMath.combining(parseArgument(), "\u{0308}")
            case "underline": return ChatMath.combining(parseArgument(), "\u{0332}")
            case "left", "right", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr", "middle":
                if pos < chars.count, chars[pos] == "." { pos += 1 }
                return ""
            case "begin", "end":
                _ = rawGroup()
                return ""
            case "displaystyle", "textstyle", "limits", "nolimits", "nonumber", "notag":
                return ""
            case "quad": return "  "
            case "qquad": return "    "
            default:
                return ChatMath.symbols[name] ?? name
            }
        }
    }

    static func script(_ body: String, map: [Character: Character], marker: String) -> String {
        guard !body.isEmpty else { return "" }
        let mapped = body.map { map[$0] }
        if mapped.allSatisfy({ $0 != nil }) { return String(mapped.compactMap { $0 }) }
        return body.count == 1 ? "\(marker)\(body)" : "\(marker)(\(body))"
    }

    static func grouped(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.count > 1 else { return t }
        let needsParens = t.contains { " +−-·×/=,".contains($0) }
        let alreadyWrapped = t.hasPrefix("(") && t.hasSuffix(")")
        return needsParens && !alreadyWrapped ? "(\(t))" : t
    }

    static func combining(_ text: String, _ mark: String) -> String {
        text.count == 1 ? text + mark : text
    }

    static let superscripts: [Character: Character] = {
        let pairs: [(String, String)] = [
            ("0123456789", "⁰¹²³⁴⁵⁶⁷⁸⁹"), ("+−-=()", "⁺⁻⁻⁼⁽⁾"),
            ("abcdefghijklmnoprstuvwxyz", "ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻ"),
            ("ABDEGHIJKLMNOPRTUVW", "ᴬᴮᴰᴱᴳᴴᴵᴶᴷᴸᴹᴺᴼᴾᴿᵀᵁⱽᵂ"), ("′∗", "′*"), ("αβγδεθφχ", "ᵅᵝᵞᵟᵋᶿᵠᵡ")
        ]
        return table(pairs)
    }()

    static let subscripts: [Character: Character] = {
        let pairs: [(String, String)] = [
            ("0123456789", "₀₁₂₃₄₅₆₇₈₉"), ("+−-=()", "₊₋₋₌₍₎"),
            ("aehijklmnoprstuvx", "ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓ"), ("βγρφχ", "ᵦᵧᵨᵩᵪ")
        ]
        return table(pairs)
    }()

    private static func table(_ pairs: [(String, String)]) -> [Character: Character] {
        var map: [Character: Character] = [:]
        for (from, to) in pairs {
            for (a, b) in zip(from, to) { map[a] = b }
        }
        return map
    }

    static let doubleStruck: [Character: Character] = [
        "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "P": "ℙ", "H": "ℍ", "E": "𝔼", "1": "𝟙"
    ]

    static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ",
        "eta": "η", "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν",
        "xi": "ξ", "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ", "sigma": "σ", "varsigma": "ς", "tau": "τ",
        "upsilon": "υ", "phi": "ϕ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ",
        "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "times": "×", "cdot": "·", "div": "÷", "pm": "±", "mp": "∓", "ast": "∗", "star": "⋆", "circ": "∘",
        "bullet": "•", "oplus": "⊕", "otimes": "⊗", "odot": "⊙",
        "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥", "ne": "≠", "neq": "≠", "approx": "≈", "equiv": "≡",
        "sim": "∼", "simeq": "≃", "cong": "≅", "propto": "∝", "ll": "≪", "gg": "≫", "prec": "≺", "succ": "≻",
        "leqslant": "⩽", "geqslant": "⩾", "coloneqq": "≔", "triangleq": "≜",
        "infty": "∞", "partial": "∂", "nabla": "∇", "sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫",
        "iint": "∬", "iiint": "∭", "oint": "∮", "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂",
        "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇", "cup": "∪", "cap": "∩", "bigcup": "⋃", "bigcap": "⋂",
        "setminus": "∖", "emptyset": "∅", "varnothing": "∅", "forall": "∀", "exists": "∃", "nexists": "∄",
        "neg": "¬", "lnot": "¬", "land": "∧", "wedge": "∧", "lor": "∨", "vee": "∨", "top": "⊤", "bot": "⊥",
        "perp": "⊥", "parallel": "∥", "mid": "∣", "angle": "∠", "triangle": "△", "square": "□",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "gets": "←", "leftrightarrow": "↔", "Rightarrow": "⇒",
        "Leftarrow": "⇐", "Leftrightarrow": "⇔", "implies": "⇒", "iff": "⇔", "mapsto": "↦",
        "longrightarrow": "⟶", "longleftarrow": "⟵", "Longrightarrow": "⟹", "uparrow": "↑", "downarrow": "↓",
        "ldots": "…", "dots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱",
        "langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋", "lceil": "⌈", "rceil": "⌉",
        "lvert": "|", "rvert": "|", "vert": "|", "lVert": "‖", "rVert": "‖", "Vert": "‖",
        "lbrace": "{", "rbrace": "}", "backslash": "\\",
        "hbar": "ℏ", "ell": "ℓ", "Re": "ℜ", "Im": "ℑ", "aleph": "ℵ", "prime": "′", "degree": "°",
        "checkmark": "✓", "dagger": "†", "therefore": "∴", "because": "∵",
        "colon": ":", "cdotp": "·", "space": " ", "enspace": " "
    ]
}
