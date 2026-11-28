import Foundation

private enum TOMLKeyQuote: Character {
    case basic = "\""
    case literal = "'"
}

private enum TOMLKeyDelimiterScan {
    case outside
    case quoted(TOMLKeyQuote)
    case basicEscape

    mutating func consumeQuotedCharacter(_ character: Character) -> Bool {
        switch self {
        case .outside:
            guard let quote = TOMLKeyQuote(rawValue: character) else { return false }
            self = .quoted(quote)
        case .quoted(.basic) where character == "\\":
            self = .basicEscape
        case let .quoted(quote) where character == quote.rawValue:
            self = .outside
        case .quoted:
            break
        case .basicEscape:
            self = .quoted(.basic)
        }
        return true
    }
}

func tomlHeaderKeyPath(_ line: String) -> [String]? {
    let array = line.hasPrefix("[[")
    let opener = array ? "[[" : "["
    let closer = array ? "]]" : "]"
    guard line.hasPrefix(opener) else { return nil }
    let start = line.index(line.startIndex, offsetBy: opener.count)
    var index = start
    var scanner = TOMLKeyDelimiterScan.outside
    while index < line.endIndex {
        let character = line[index]
        if scanner.consumeQuotedCharacter(character) {
            index = line.index(after: index)
            continue
        }
        if character == "#" {
            return nil
        } else if line[index...].hasPrefix(closer) {
            let closeEnd = line.index(index, offsetBy: closer.count)
            let tail = line[closeEnd...].trimmingCharacters(in: .whitespaces)
            guard tail.isEmpty || tail.hasPrefix("#") else { return nil }
            return splitTOMLKeyPath(String(line[start ..< index]))
        }
        index = line.index(after: index)
    }
    return nil
}

func tomlKeyValueKeyPath(_ line: String) -> [String]? {
    var scanner = TOMLKeyDelimiterScan.outside
    for index in line.indices {
        let character = line[index]
        if scanner.consumeQuotedCharacter(character) { continue }
        if character == "=" {
            return splitTOMLKeyPath(String(line[..<index]))
        } else if character == "#" {
            return nil
        }
    }
    return nil
}

func tomlScanningLine(_ line: String, at index: Int) -> String {
    index == 0 && line.hasPrefix("\u{FEFF}") ? String(line.dropFirst()) : line
}

struct TOMLPhysicalLine {
    let content: String
    let ending: String

    var text: String { content + ending }
}

func tomlPhysicalLines(_ text: String) -> [TOMLPhysicalLine] {
    var lines: [TOMLPhysicalLine] = []
    let scalars = text.unicodeScalars
    var start = scalars.startIndex
    var index = start
    while index < scalars.endIndex {
        guard scalars[index] == "\n" else {
            index = scalars.index(after: index)
            continue
        }
        var contentEnd = index
        var ending = "\n"
        if contentEnd > start {
            let previous = scalars.index(before: contentEnd)
            if scalars[previous] == "\r" {
                contentEnd = previous
                ending = "\r\n"
            }
        }
        lines.append(TOMLPhysicalLine(content: String(text[start ..< contentEnd]), ending: ending))
        start = scalars.index(after: index)
        index = start
    }
    lines.append(TOMLPhysicalLine(content: String(text[start...]), ending: ""))
    return lines
}

func splitTOMLKeyPath(_ value: String) -> [String]? {
    var result: [String] = []
    var current = ""
    var state = TOMLKeyComponent.bare
    var index = value.startIndex

    while index < value.endIndex {
        let character = value[index]
        switch state {
        case let .quoted(quote):
            if quote == .basic, character == "\\" {
                guard let escape = tomlEscape(in: value, after: index) else { return nil }
                current += escape.value
                index = escape.nextIndex
                continue
            }
            if character == quote.rawValue {
                state = .closedQuote
            } else {
                current.append(character)
            }
        case .bare, .closedQuote:
            if let quote = TOMLKeyQuote(rawValue: character) {
                guard current.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
                current = ""
                state = .quoted(quote)
            } else if character == "." {
                guard let key = state.key(current) else { return nil }
                result.append(key)
                current = ""
                state = .bare
            } else if case .closedQuote = state {
                guard character.isWhitespace else { return nil }
            } else {
                current.append(character)
            }
        }
        index = value.index(after: index)
    }

    guard let key = state.key(current) else { return nil }
    result.append(key)
    return result
}

private enum TOMLKeyComponent {
    case bare
    case quoted(TOMLKeyQuote)
    case closedQuote

    func key(_ text: String) -> String? {
        let key: String
        switch self {
        case .bare:
            key = text.trimmingCharacters(in: .whitespaces)
        case .closedQuote:
            key = text
        case .quoted:
            return nil
        }
        return key.isEmpty ? nil : key
    }
}

private func tomlEscape(
    in text: String,
    after backslash: String.Index
) -> (value: String, nextIndex: String.Index)? {
    let escapeIndex = text.index(after: backslash)
    guard escapeIndex < text.endIndex else { return nil }

    switch text[escapeIndex] {
    case "b": return ("\u{08}", text.index(after: escapeIndex))
    case "t": return ("\t", text.index(after: escapeIndex))
    case "n": return ("\n", text.index(after: escapeIndex))
    case "f": return ("\u{0C}", text.index(after: escapeIndex))
    case "r": return ("\r", text.index(after: escapeIndex))
    case "e": return ("\u{1B}", text.index(after: escapeIndex))
    case "\"": return ("\"", text.index(after: escapeIndex))
    case "\\": return ("\\", text.index(after: escapeIndex))
    case "x": return tomlUnicodeEscape(in: text, after: escapeIndex, width: 2)
    case "u": return tomlUnicodeEscape(in: text, after: escapeIndex, width: 4)
    case "U": return tomlUnicodeEscape(in: text, after: escapeIndex, width: 8)
    default: return nil
    }
}

private func tomlUnicodeEscape(
    in text: String,
    after marker: String.Index,
    width: Int
) -> (value: String, nextIndex: String.Index)? {
    let digitsStart = text.index(after: marker)
    guard let digitsEnd = text.index(
        digitsStart,
        offsetBy: width,
        limitedBy: text.endIndex
    ) else { return nil }

    let digits = text[digitsStart ..< digitsEnd]
    guard digits.utf8.allSatisfy(\.isASCIIHexDigit),
          let scalarValue = UInt32(digits, radix: 16),
          let scalar = Unicode.Scalar(scalarValue)
    else { return nil }

    return (String(scalar), digitsEnd)
}

private extension UInt8 {
    var isASCIIHexDigit: Bool {
        (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(self)
            || (UInt8(ascii: "A") ... UInt8(ascii: "F")).contains(self)
            || (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains(self)
    }
}
