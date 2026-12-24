import SwiftUI

/// Languages the read-only code view colors. Unknown text files show plain.
enum CodeLanguage: String {
    case swift, csharp, ts, js, python, shell, json, yaml, html, css, sql, go, rust, c, java, kotlin, ruby, php, markdown, xml, toml, powershell

    init?(ext: String) {
        switch ext {
        case "swift": self = .swift
        case "cs": self = .csharp
        case "ts", "tsx", "mts", "cts": self = .ts
        case "js", "jsx", "mjs", "cjs": self = .js
        case "py", "pyw": self = .python
        case "sh", "bash", "zsh", "fish": self = .shell
        case "json", "jsonc", "slnx", "csproj": self = ext == "json" || ext == "jsonc" ? .json : .xml
        case "yml", "yaml": self = .yaml
        case "html", "htm": self = .html
        case "css", "scss", "less": self = .css
        case "sql": self = .sql
        case "go": self = .go
        case "rs": self = .rust
        case "c", "h", "cpp", "cc", "hpp", "m", "mm": self = .c
        case "java": self = .java
        case "kt", "kts": self = .kotlin
        case "rb": self = .ruby
        case "php": self = .php
        case "md", "markdown": return nil
        case "xml", "plist", "xaml", "svg": self = .xml
        case "toml": self = .toml
        case "ps1", "psm1": self = .powershell
        default: return nil
        }
    }

    var lineComment: [String] {
        switch self {
        case .python, .shell, .yaml, .ruby, .toml, .powershell: return ["#"]
        case .sql: return ["--"]
        case .json, .html, .xml, .css, .markdown: return []
        case .php: return ["//", "#"]
        default: return ["//"]
        }
    }

    var blockComment: (String, String)? {
        switch self {
        case .html, .xml, .markdown: return ("<!--", "-->")
        case .python, .shell, .yaml, .ruby, .toml, .json: return nil
        case .powershell: return ("<#", "#>")
        default: return ("/*", "*/")
        }
    }

    var keywords: Set<String> {
        switch self {
        case .swift: return ["import", "struct", "class", "enum", "protocol", "extension", "func", "var", "let", "if", "else", "guard", "return",
                             "for", "in", "while", "switch", "case", "default", "break", "continue", "throw", "throws", "try", "catch", "do",
                             "async", "await", "self", "Self", "nil", "true", "false", "static", "private", "public", "internal", "fileprivate",
                             "final", "init", "deinit", "where", "some", "any", "inout", "defer", "weak", "unowned", "override", "mutating", "typealias"]
        case .csharp: return ["using", "namespace", "class", "struct", "record", "interface", "enum", "public", "private", "internal", "protected",
                              "static", "readonly", "const", "void", "var", "new", "return", "if", "else", "for", "foreach", "in", "while", "switch",
                              "case", "default", "break", "continue", "throw", "try", "catch", "finally", "async", "await", "null", "true", "false",
                              "this", "base", "string", "int", "long", "bool", "byte", "object", "sealed", "override", "virtual", "abstract", "is", "as"]
        case .ts, .js: return ["import", "export", "from", "default", "const", "let", "var", "function", "return", "if", "else", "for", "of", "in",
                               "while", "switch", "case", "break", "continue", "throw", "try", "catch", "finally", "async", "await", "new", "class",
                               "extends", "null", "undefined", "true", "false", "this", "typeof", "instanceof", "interface", "type", "enum",
                               "implements", "public", "private", "readonly", "as", "void"]
        case .python: return ["import", "from", "as", "def", "class", "return", "if", "elif", "else", "for", "in", "while", "break", "continue",
                              "try", "except", "finally", "raise", "with", "lambda", "yield", "None", "True", "False", "and", "or", "not", "is",
                              "pass", "global", "nonlocal", "async", "await", "self"]
        case .shell: return ["if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "case", "esac", "function", "return",
                             "local", "export", "echo", "exit", "set", "unset", "trap"]
        case .go: return ["package", "import", "func", "var", "const", "type", "struct", "interface", "return", "if", "else", "for", "range",
                          "switch", "case", "default", "go", "defer", "chan", "map", "nil", "true", "false", "break", "continue"]
        case .rust: return ["use", "mod", "fn", "let", "mut", "const", "struct", "enum", "impl", "trait", "pub", "return", "if", "else", "for",
                            "in", "while", "loop", "match", "self", "Self", "true", "false", "async", "await", "where", "crate"]
        case .sql: return ["select", "from", "where", "insert", "into", "values", "update", "set", "delete", "create", "table", "index", "join",
                           "left", "inner", "on", "and", "or", "not", "null", "as", "group", "by", "order", "limit", "returning", "with"]
        case .json, .yaml, .toml: return ["true", "false", "null"]
        case .c, .java, .kotlin, .php, .ruby, .powershell, .css, .html, .xml, .markdown:
            return ["if", "else", "for", "while", "return", "class", "public", "private", "static", "void", "int", "true", "false", "null",
                    "new", "def", "end", "fun", "val", "var", "function", "struct", "include", "import", "package"]
        }
    }

    /// SQL and PowerShell keywords match in any case.
    var caseInsensitive: Bool { self == .sql || self == .powershell }
}

/// Colors one line at a time; carries "inside a block comment" across lines.
struct Highlighter {
    let lang: CodeLanguage?

    enum Kind: Equatable { case plain, keyword, string, comment, number }
    struct Token: Equatable { var text: String; var kind: Kind }

    /// The line's tokens and whether a block comment is still open after it.
    func tokens(_ line: String, inComment: Bool) -> ([Token], Bool) {
        guard let lang else { return ([Token(text: line, kind: .plain)], false) }
        var out: [Token] = []
        var open = inComment
        var i = line.startIndex
        var plain = ""
        func flush() { if !plain.isEmpty { out.append(Token(text: plain, kind: .plain)); plain = "" } }
        while i < line.endIndex {
            let rest = line[i...]
            if open, let (_, close) = lang.blockComment {
                if let r = rest.range(of: close) {
                    out.append(Token(text: String(line[i..<r.upperBound]), kind: .comment)); i = r.upperBound; open = false
                } else {
                    out.append(Token(text: String(rest), kind: .comment)); i = line.endIndex
                }
                continue
            }
            if let (start, _) = lang.blockComment, rest.hasPrefix(start) {
                flush(); open = true
                out.append(Token(text: start, kind: .comment)); i = line.index(i, offsetBy: start.count)
                continue
            }
            if lang.lineComment.contains(where: { rest.hasPrefix($0) }) {
                flush(); out.append(Token(text: String(rest), kind: .comment)); i = line.endIndex
                continue
            }
            let c = line[i]
            if c == "\"" || c == "'" || c == "`" {
                flush()
                var j = line.index(after: i)
                while j < line.endIndex, line[j] != c {
                    if line[j] == "\\" { j = line.index(after: j); if j == line.endIndex { break } }
                    j = line.index(after: j)
                }
                let end = j < line.endIndex ? line.index(after: j) : line.endIndex
                out.append(Token(text: String(line[i..<end]), kind: .string)); i = end
                continue
            }
            if c.isNumber, plain.last.map({ !$0.isLetter && $0 != "_" }) ?? true {
                flush()
                var j = i
                while j < line.endIndex, line[j].isHexDigit || line[j] == "." || line[j] == "_" || line[j] == "x" { j = line.index(after: j) }
                out.append(Token(text: String(line[i..<j]), kind: .number)); i = j
                continue
            }
            if c.isLetter || c == "_" {
                var j = i
                while j < line.endIndex, line[j].isLetter || line[j].isNumber || line[j] == "_" { j = line.index(after: j) }
                let word = String(line[i..<j])
                if lang.keywords.contains(lang.caseInsensitive ? word.lowercased() : word) {
                    flush(); out.append(Token(text: word, kind: .keyword))
                } else {
                    plain += word
                }
                i = j
                continue
            }
            plain.append(c)
            i = line.index(after: i)
        }
        flush()
        return (out, open)
    }

    static func color(_ k: Kind) -> Color {
        switch k {
        case .plain: return Pit.ink
        case .keyword: return Color(hex: 0xFF7AB2)
        case .string: return Color(hex: 0xFFC659)
        case .comment: return Pit.ink3
        case .number: return Color(hex: 0x9EF0C0)
        }
    }

    func attributed(_ line: String, inComment: Bool) -> (AttributedString, Bool) {
        let (toks, open) = tokens(line, inComment: inComment)
        var s = AttributedString()
        for t in toks {
            var part = AttributedString(t.text)
            part.foregroundColor = Self.color(t.kind)
            s += part
        }
        return (s, open)
    }
}

/// Read-only, syntax-colored view of a text or code file, with line numbers.
/// Lines render lazily, so a long file scrolls smoothly.
struct CodeView: View {
    /// How much of a text file the preview fetches; the whole file is a download away.
    nonisolated static let previewBytes: Int64 = 1024 * 1024
    let url: URL
    let name: String
    var partial = false
    @State private var lines: [AttributedString] = []
    @State private var wrap = false

    var body: some View {
        // A ScrollView centers content smaller than itself; the min frame
        // keeps code at the top left, like an editor.
        GeometryReader { geo in
            ScrollView(wrap ? .vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if partial {
                        Text("Showing the first \(Self.previewBytes.byteText). Download it for the whole file.")
                            .font(.pitCaption).foregroundStyle(Pit.amberInk).padding(.bottom, 8)
                    }
                    ForEach(lines.indices, id: \.self) { i in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(i + 1)").foregroundStyle(Pit.ink3).frame(minWidth: 32, alignment: .trailing)
                            Text(lines[i]).fixedSize(horizontal: !wrap, vertical: true)
                        }
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                    }
                }
                .padding(12)
                .frame(minWidth: geo.size.width, maxWidth: wrap ? geo.size.width : nil,
                       minHeight: geo.size.height, alignment: .topLeading)
            }
        }
        .background(Pit.surface1)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { wrap.toggle() } label: { Image(systemName: wrap ? "text.alignleft" : "arrow.turn.down.left") }
                    .accessibilityLabel(wrap ? "Don't wrap lines" : "Wrap lines")
            }
        }
        .task(id: url) { lines = await Self.load(url, name: name) }
    }

    /// Reads at most previewBytes and colors it off the main thread.
    nonisolated static func load(_ url: URL, name: String) async -> [AttributedString] {
        await Task.detached(priority: .userInitiated) {
            guard let h = try? FileHandle(forReadingFrom: url) else { return [AttributedString("Couldn't open the file")] }
            defer { try? h.close() }
            let data = (try? h.read(upToCount: Int(previewBytes))) ?? Data()
            let text = String(decoding: data, as: UTF8.self)
            let hl = Highlighter(lang: CodeLanguage(ext: (name as NSString).pathExtension.lowercased()))
            var open = false
            return text.split(separator: "\n", omittingEmptySubsequences: false).map { raw in
                let line = String(raw.hasSuffix("\r") ? raw.dropLast() : raw).replacingOccurrences(of: "\t", with: "    ")
                let (s, o) = hl.attributed(line, inComment: open)
                open = o
                return s
            }
        }.value
    }
}
