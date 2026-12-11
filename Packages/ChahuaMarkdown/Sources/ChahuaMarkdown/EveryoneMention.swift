import Foundation

/// Wire tokens inside backtick code are literal. Ranges use UTF-16 for native text editors.
public enum EveryoneMention {
    static let wireToken: StaticString = "@[all]"
    public static let token = wireToken.description

    public static func ranges(in text: String) -> [NSRange] {
        guard text.contains(token) else { return [] }
        let source = text as NSString
        let code = codeRanges(in: text)
        var result: [NSRange] = []
        var start = 0
        var region = 0
        while start < source.length {
            let range = source.range(
                of: token, options: .literal,
                range: NSRange(location: start, length: source.length - start))
            guard range.location != NSNotFound else { break }
            while region < code.count, NSMaxRange(code[region]) <= range.location { region += 1 }
            if region == code.count || range.location < code[region].location {
                result.append(range)
            }
            start = NSMaxRange(range)
        }
        return result
    }

    public static func codeRanges(in text: String) -> [NSRange] {
        guard text.contains("`") else { return [] }
        let source = Array(text.utf16)
        let tick: UInt16 = 0x60
        var ranges: [NSRange] = []
        var paragraphStart = 0
        var lineStart = 0
        var listIndents: [Int] = []
        var fence: (start: Int, width: Int)?

        func tickEnd(_ start: Int, before end: Int) -> Int {
            var index = start
            while index < end, source[index] == tick { index += 1 }
            return index
        }

        func scanInline(until end: Int) {
            var index = paragraphStart
            while index < end {
                if source[index] == 0x5C, index + 1 < end,
                    source[index + 1] == tick || source[index + 1] == 0x5C
                {
                    index += 2
                } else if source[index] == tick {
                    let open = index
                    index = tickEnd(index, before: end)
                    var scan = index
                    while scan < end {
                        guard source[scan] == tick else {
                            scan += 1
                            continue
                        }
                        let close = tickEnd(scan, before: end)
                        if close - scan == index - open {
                            ranges.append(NSRange(location: open, length: close - open))
                            index = close
                            break
                        }
                        scan = close
                    }
                } else {
                    index += 1
                }
            }
        }

        // An inline span can cross a blank line, but not a fence or list-item boundary.
        while lineStart < source.count {
            var lineEnd = lineStart
            while lineEnd < source.count, source[lineEnd] != 0x0A, source[lineEnd] != 0x0D {
                lineEnd += 1
            }
            var nextLine = min(lineEnd + 1, source.count)
            if lineEnd < source.count, source[lineEnd] == 0x0D,
                nextLine < source.count, source[nextLine] == 0x0A
            {
                nextLine += 1
            }
            var body = lineStart
            var column = 0
            func skipSpaces() {
                while body < lineEnd, Self.isSpace(source[body]) {
                    column += source[body] == 0x09 ? 4 - column % 4 : 1
                    body += 1
                }
            }
            skipSpaces()
            var boundary = false
            if body < lineEnd {
                while let indent = listIndents.last, indent > column {
                    listIndents.removeLast()
                    boundary = true
                }
                if boundary, let open = fence {
                    ranges.append(NSRange(location: open.start, length: lineStart - open.start))
                    fence = nil
                }
            }
            var indent = listIndents.last ?? 0
            if fence == nil {
                while column < indent + 4,
                    let marker = listMarkerEnd(source, from: body, before: lineEnd)
                {
                    column += marker - body
                    let markerColumn = column
                    body = marker
                    skipSpaces()
                    let gap = column - markerColumn
                    indent = markerColumn + ((1...4).contains(gap) ? gap : 1)
                    listIndents.append(indent)
                    boundary = true
                }
            }
            let afterTicks = tickEnd(body, before: lineEnd)
            let width = afterTicks - body
            if let open = fence {
                if column < indent + 4, width >= open.width,
                    source[afterTicks..<lineEnd].allSatisfy(Self.isSpace)
                {
                    ranges.append(NSRange(location: open.start, length: nextLine - open.start))
                    fence = nil
                }
                paragraphStart = nextLine
            } else if column < indent + 4, width >= 3,
                !source[afterTicks..<lineEnd].contains(tick)
            {
                scanInline(until: lineStart)
                fence = (lineStart, width)
                paragraphStart = nextLine
            } else if boundary {
                scanInline(until: lineStart)
                paragraphStart = lineStart
            }
            lineStart = nextLine
        }
        if let open = fence {
            ranges.append(NSRange(location: open.start, length: source.count - open.start))
        } else {
            scanInline(until: source.count)
        }
        return ranges
    }

    private static func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }

    private static func listMarkerEnd(_ source: [UInt16], from start: Int, before end: Int) -> Int?
    {
        guard start < end else { return nil }
        var index = start
        if source[index] == 0x2D || source[index] == 0x2B {
            index += 1
        } else {
            while index < end, index - start < 9, (0x30...0x39).contains(source[index]) {
                index += 1
            }
            guard index > start, index < end, source[index] == 0x2E || source[index] == 0x29 else {
                return nil
            }
            index += 1
        }
        return index == end || isSpace(source[index]) ? index : nil
    }
}
