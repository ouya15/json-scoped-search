import SwiftUI
import AppKit

// MARK: - Engine ─────────────────────────────────────────────
// 单遍流式解析器：不构建对象图，字节进字节出。
// - O(n) 时间，输出缓冲区一次预分配
// - 保留原始 key 顺序（JSONSerialization 做不到）
// - 字符串内容原样拷贝（含转义序列），无解码/重编码开销
// - 错误精确到行:列

struct JSONStats {
    var objects = 0
    var arrays = 0
    var strings = 0
    var numbers = 0
    var maxDepth = 0
}

enum JSONEngineError: LocalizedError {
    case parse(line: Int, col: Int, message: String)

    var errorDescription: String? {
        switch self {
        case let .parse(line, col, message):
            return "第 \(line) 行第 \(col) 列：\(message)"
        }
    }
}

private let kTrue: [UInt8] = Array("true".utf8)
private let kFalse: [UInt8] = Array("false".utf8)
private let kNull: [UInt8] = Array("null".utf8)

final class JSONStreamParser {
    private let buf: UnsafeBufferPointer<UInt8>
    private var pos = 0
    private var out: [UInt8]
    private var depth = 0
    private var indentLine: [UInt8] = []
    private let pretty: Bool
    private let indentUnit: [UInt8]
    private(set) var stats = JSONStats()

    init(buf: UnsafeBufferPointer<UInt8>, pretty: Bool, indentWidth: Int = 2) {
        self.buf = buf
        self.pretty = pretty
        self.indentUnit = Array(repeating: 0x20, count: indentWidth)
        self.out = []
        out.reserveCapacity(buf.count * (pretty ? 2 : 1) + 64)
    }

    func run() throws -> (String, JSONStats) {
        skipWS()
        guard pos < buf.count else {
            throw JSONEngineError.parse(line: 1, col: 1, message: "输入为空")
        }
        try parseValue()
        skipWS()
        if pos < buf.count {
            throw err("JSON 结束后存在多余内容")
        }
        return (String(decoding: out, as: UTF8.self), stats)
    }

    // MARK: value dispatch

    private func parseValue() throws {
        skipWS()
        guard pos < buf.count else { throw err("期望一个值，但输入已结束") }
        switch buf[pos] {
        case 0x7B: try parseObject()                    // {
        case 0x5B: try parseArray()                     // [
        case 0x22: try parseString()                    // "
        case 0x74: try parseLiteral(kTrue)              // t
        case 0x66: try parseLiteral(kFalse)             // f
        case 0x6E: try parseLiteral(kNull)              // n
        case 0x2D, 0x30...0x39: try parseNumber()       // - 0-9
        case 0x7D: throw err("意外的 '}'")
        case 0x5D: throw err("意外的 ']'")
        case 0x2C: throw err("意外的 ','")
        default: throw err("非法字符 '\(scalarAt(pos))'")
        }
    }

    private func parseObject() throws {
        try pushDepth()
        stats.objects += 1
        out.append(0x7B)
        pos += 1
        skipWS()
        guard pos < buf.count else { throw err("期望字符串键，但输入已结束") }
        if buf[pos] == 0x7D {                           // 空对象
            pos += 1
            out.append(0x7D)
            popDepth()
            return
        }
        while true {
            if pretty { newlineIndent() }
            guard pos < buf.count else { throw err("期望字符串键，但输入已结束") }
            guard buf[pos] == 0x22 else { throw err("期望字符串键") }
            try parseString()
            skipWS()
            guard pos < buf.count else { throw err("期望 ':'") }
            guard buf[pos] == 0x3A else { throw err("期望 ':'") }
            pos += 1
            out.append(0x3A)
            if pretty { out.append(0x20) }
            try parseValue()
            skipWS()
            guard pos < buf.count else { throw err("期望 ',' 或 '}'") }
            if buf[pos] == 0x2C {
                out.append(0x2C)
                pos += 1
                skipWS()
                continue
            }
            if buf[pos] == 0x7D { break }
            throw err("期望 ',' 或 '}'")
        }
        pos += 1
        popDepth()
        if pretty { newlineIndent() }
        out.append(0x7D)
    }

    private func parseArray() throws {
        try pushDepth()
        stats.arrays += 1
        out.append(0x5B)
        pos += 1
        skipWS()
        guard pos < buf.count else { throw err("期望值或 ']'") }
        if buf[pos] == 0x5D {                           // 空数组
            pos += 1
            out.append(0x5D)
            popDepth()
            return
        }
        while true {
            if pretty { newlineIndent() }
            try parseValue()
            skipWS()
            guard pos < buf.count else { throw err("期望 ',' 或 ']'") }
            if buf[pos] == 0x2C {
                out.append(0x2C)
                pos += 1
                skipWS()
                continue
            }
            if buf[pos] == 0x5D { break }
            throw err("期望 ',' 或 ']'")
        }
        pos += 1
        popDepth()
        if pretty { newlineIndent() }
        out.append(0x5D)
    }

    /// 字符串原样拷贝（不解码转义），仅做合法性校验
    private func parseString() throws {
        let start = pos
        pos += 1
        while true {
            guard pos < buf.count else { throw err("字符串未闭合") }
            let b = buf[pos]
            if b == 0x22 { pos += 1; break }            // 闭引号
            if b == 0x5C {                              // 反斜杠
                pos += 1
                guard pos < buf.count else { throw err("字符串未闭合") }
                switch buf[pos] {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                    pos += 1                            // " \ / b f n r t
                case 0x75:                              // u
                    pos += 1
                    guard pos + 3 < buf.count else { throw err("\\u 转义不完整") }
                    for i in 0..<4 {
                        guard hexVal(buf[pos + i]) != nil else { throw err("\\u 转义包含非法字符") }
                    }
                    pos += 4
                default:
                    throw err("非法转义 '\\\(scalarAt(pos))'")
                }
                continue
            }
            if b < 0x20 { throw err("字符串内含未转义的控制字符") }
            pos += 1
        }
        out.append(contentsOf: UnsafeBufferPointer(start: buf.baseAddress! + start, count: pos - start))
        stats.strings += 1
    }

    private func parseNumber() throws {
        let start = pos
        if buf[pos] == 0x2D { pos += 1 }                // 负号
        guard pos < buf.count, isDigit(buf[pos]) else { throw err("非法数字") }
        if buf[pos] == 0x30 {
            pos += 1                                    // 前导 0 必须单独
        } else {
            while pos < buf.count, isDigit(buf[pos]) { pos += 1 }
        }
        if pos < buf.count, buf[pos] == 0x2E {          // 小数
            pos += 1
            guard pos < buf.count, isDigit(buf[pos]) else { throw err("小数部分缺失") }
            while pos < buf.count, isDigit(buf[pos]) { pos += 1 }
        }
        if pos < buf.count, buf[pos] == 0x65 || buf[pos] == 0x45 {  // 指数
            pos += 1
            if pos < buf.count, buf[pos] == 0x2B || buf[pos] == 0x2D { pos += 1 }
            guard pos < buf.count, isDigit(buf[pos]) else { throw err("指数部分缺失") }
            while pos < buf.count, isDigit(buf[pos]) { pos += 1 }
        }
        out.append(contentsOf: UnsafeBufferPointer(start: buf.baseAddress! + start, count: pos - start))
        stats.numbers += 1
    }

    private func parseLiteral(_ ascii: [UInt8]) throws {
        guard pos + ascii.count <= buf.count else { throw err("非法字面量") }
        for i in 0..<ascii.count {
            guard buf[pos + i] == ascii[i] else { throw err("非法字面量") }
        }
        pos += ascii.count
        out.append(contentsOf: ascii)
    }

    // MARK: helpers

    private func pushDepth() throws {
        depth += 1
        if depth > 10_000 { throw err("嵌套层级超过 10000，疑似恶意/损坏数据") }
        if depth > stats.maxDepth { stats.maxDepth = depth }
        indentLine.append(contentsOf: indentUnit)
    }

    private func popDepth() {
        depth -= 1
        indentLine.removeLast(indentUnit.count)
    }

    private func newlineIndent() {
        out.append(0x0A)
        out.append(contentsOf: indentLine)
    }

    private func skipWS() {
        while pos < buf.count {
            switch buf[pos] {
            case 0x20, 0x09, 0x0A, 0x0D: pos += 1
            default: return
            }
        }
    }

    private func err(_ message: String) -> JSONEngineError {
        var line = 1
        var lastNL = -1
        let limit = min(pos, buf.count)
        for i in 0..<limit where buf[i] == 0x0A {
            line += 1
            lastNL = i
        }
        return JSONEngineError.parse(line: line, col: pos - lastNL, message: message)
    }

    private func scalarAt(_ i: Int) -> String {
        let b = buf[min(i, buf.count - 1)]
        return b >= 0x20 && b < 0x7F ? String(UnicodeScalar(b)) : "0x\(String(b, radix: 16))"
    }

    private func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
}

func hexVal(_ b: UInt8) -> UInt32? {
    switch b {
    case 0x30...0x39: return UInt32(b - 0x30)
    case 0x41...0x46: return UInt32(b - 0x41 + 10)
    case 0x61...0x66: return UInt32(b - 0x61 + 10)
    default: return nil
    }
}

private func appendUTF8(_ cp: UInt32, to out: inout [UInt8]) {
    switch cp {
    case 0x00...0x7F:
        out.append(UInt8(cp))
    case 0x80...0x7FF:
        out.append(UInt8(0xC0 | (cp >> 6)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    case 0x800...0xFFFF:
        out.append(UInt8(0xE0 | (cp >> 12)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    default:
        out.append(UInt8(0xF0 | (cp >> 18)))
        out.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
    }
}

enum JSONEngine {

    static func beautify(_ s: String) throws -> (String, JSONStats) {
        let bytes = Array(s.utf8)
        return try bytes.withUnsafeBufferPointer { buf in
            try JSONStreamParser(buf: buf, pretty: true).run()
        }
    }

    static func compress(_ s: String) throws -> (String, JSONStats) {
        let bytes = Array(s.utf8)
        return try bytes.withUnsafeBufferPointer { buf in
            try JSONStreamParser(buf: buf, pretty: false).run()
        }
    }

    /// 加转义：合法 JSON 先压缩再转义；否则原样转义
    static func escape(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        var target = t
        if let compressed = try? compress(t) { target = compressed.0 }
        let bytes = Array(target.utf8)
        return bytes.withUnsafeBufferPointer { buf in
            var out = [UInt8]()
            out.reserveCapacity(buf.count + 16)
            out.append(0x22)
            for b in buf {
                switch b {
                case 0x22: out.append(0x5C); out.append(0x22)   // \"
                case 0x5C: out.append(0x5C); out.append(0x5C)   // \\
                case 0x0A: out.append(0x5C); out.append(0x6E)   // \n
                case 0x0D: out.append(0x5C); out.append(0x72)   // \r
                case 0x09: out.append(0x5C); out.append(0x74)   // \t
                case let c where c < 0x20:
                    out.append(0x5C); out.append(0x75); out.append(0x30); out.append(0x30)
                    out.append(hexDigitByte(c >> 4)); out.append(hexDigitByte(c & 0x0F))
                default:
                    out.append(b)
                }
            }
            out.append(0x22)
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// 去转义：还原转义字符串；若结果是合法 JSON 则顺带美化
    static func unescape(_ s: String) -> (String, JSONStats?) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return ("", nil) }

        // 已经是合法 JSON 对象/数组 → 直接美化
        if let first = t.utf8.first, first == 0x7B || first == 0x5B,
           let pretty = try? beautify(t) {
            return (pretty.0, pretty.1)
        }

        // 解码转义（单遍，支持 \uXXXX 与代理对）
        let bytes = Array(t.utf8)
        let decoded = bytes.withUnsafeBufferPointer { buf -> [UInt8] in
            var work = buf
            if buf.count >= 2 && buf[0] == 0x22 && buf[buf.count - 1] == 0x22 {
                work = UnsafeBufferPointer(start: buf.baseAddress! + 1, count: buf.count - 2)
            }
            return decodeEscapes(work)
        }

        let decodedStr = String(decoding: decoded, as: UTF8.self)
        if let pretty = try? beautify(decodedStr) {
            return (pretty.0, pretty.1)
        }
        return (decodedStr, nil)
    }

    // MARK: private

    private static func decodeEscapes(_ buf: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(buf.count)
        var i = 0
        while i < buf.count {
            let b = buf[i]
            if b != 0x5C { out.append(b); i += 1; continue }
            i += 1
            guard i < buf.count else { out.append(0x5C); break }
            switch buf[i] {
            case 0x22: out.append(0x22); i += 1
            case 0x5C: out.append(0x5C); i += 1
            case 0x2F: out.append(0x2F); i += 1
            case 0x62: out.append(0x08); i += 1
            case 0x66: out.append(0x0C); i += 1
            case 0x6E: out.append(0x0A); i += 1
            case 0x72: out.append(0x0D); i += 1
            case 0x74: out.append(0x09); i += 1
            case 0x75:
                i += 1
                guard i + 3 < buf.count,
                      let h0 = hexVal(buf[i]), let h1 = hexVal(buf[i + 1]),
                      let h2 = hexVal(buf[i + 2]), let h3 = hexVal(buf[i + 3]) else {
                    out.append(0x5C); out.append(0x75)      // 残缺转义原样保留
                    continue
                }
                var cp = (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
                i += 4
                if cp >= 0xD800 && cp <= 0xDBFF,
                   i + 5 < buf.count, buf[i] == 0x5C, buf[i + 1] == 0x75,
                   let l0 = hexVal(buf[i + 2]), let l1 = hexVal(buf[i + 3]),
                   let l2 = hexVal(buf[i + 4]), let l3 = hexVal(buf[i + 5]) {
                    let lo = (l0 << 12) | (l1 << 8) | (l2 << 4) | l3
                    if lo >= 0xDC00 && lo <= 0xDFFF {       // 合成代理对
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                        i += 6
                    }
                }
                if cp >= 0xD800 && cp <= 0xDFFF {
                    appendUTF8(0xFFFD, to: &out)            // 孤立代理 → U+FFFD
                } else {
                    appendUTF8(cp, to: &out)
                }
            default:
                out.append(0x5C); out.append(buf[i]); i += 1
            }
        }
        return out
    }

    private static func hexDigitByte(_ v: UInt8) -> UInt8 {
        v < 10 ? 0x30 + v : 0x61 + v - 10
    }
}

// MARK: - Editor ─────────────────────────────────────────────
// NSTextView 替代 TextEditor：
// - 非连续布局（allowsNonContiguousLayout），只排版可视区域
// - 文本驻留在 TextKit 内部，SwiftUI 不参与每次按键的重绘
// - 长度统计走 NSString.length，O(1)

final class DocRef {
    weak var textView: NSTextView?
    /// 最近一次 set 的文本快照。原生不可变 String，可安全地在后台线程读取，
    /// 避免后台搜索直接读 NSTextStorage（主线程可变）造成数据竞争。
    private(set) var snapshot: String = ""

    var text: String { textView?.string ?? "" }

    func set(_ s: String) {
        snapshot = s
        guard let tv = textView else { return }
        tv.string = s
        tv.undoManager?.removeAllActions()      // 避免大文本滞留 undo 栈
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }
}

// MARK: - Search Highlighting ────────────────────────────────
// 用 NSLayoutManager 临时属性高亮匹配，不改动文本本身；
// 文本被整体替换（tv.string =）时临时属性自动失效，无需手动清理残留。

enum TextHighlighter {
    static let currentFG = NSColor.black

    static func clear(_ tv: NSTextView) {
        guard let lm = tv.layoutManager, let ts = tv.textStorage else { return }
        let full = NSRange(location: 0, length: (ts.string as NSString).length)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
    }

    static func findMatches(in text: String, query: String, caseSensitive: Bool, limit: Int) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let qBytes = Array(query.utf8)
        // 快速路径：纯 ASCII 查询走字节级扫描，避开 NSString 的 Unicode 大小写折叠开销
        if qBytes.allSatisfy({ $0 < 0x80 }) {
            return findASCII(in: text, query: qBytes, caseSensitive: caseSensitive, limit: limit)
        }
        // 回退：非 ASCII 查询用 NSString 的 Unicode 感知搜索（保证正确性）
        return findViaNSString(in: text, query: query, caseSensitive: caseSensitive, limit: limit)
    }

    private static func findASCII(in text: String, query: [UInt8], caseSensitive: Bool, limit: Int) -> [NSRange] {
        if let fast = text.utf8.withContiguousStorageIfAvailable({ buf in
            scanBytes(buf, query: query, caseSensitive: caseSensitive, limit: limit)
        }) {
            return fast
        }
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBufferPointer { buf in
            scanBytes(buf, query: query, caseSensitive: caseSensitive, limit: limit)
        }
    }

    /// 单遍字节扫描。返回的 NSRange 是 UTF-16 偏移（与 TextKit 一致）：
    /// 逐字符累计 UTF-16 宽度（1/2/3 字节 UTF-8 → 1，4 字节 → 2）。
    /// ASCII 查询不可能命中多字节字符内部（其字节均 ≥ 0x80），故可整字符跳过。
    private static func scanBytes(_ doc: UnsafeBufferPointer<UInt8>, query: [UInt8],
                                  caseSensitive: Bool, limit: Int) -> [NSRange] {
        let n = doc.count
        let qn = query.count
        var results: [NSRange] = []
        guard qn > 0, n >= qn else { return results }
        let q = caseSensitive ? query : query.map(lowerASCII)
        let first = q[0]
        let lastStart = n - qn
        var i = 0
        var utf16 = 0
        while i <= lastStart && results.count < limit {
            let b = doc[i]
            if b < 0x80 {
                // ASCII 字节：候选匹配位置
                let lb = caseSensitive ? b : lowerASCII(b)
                if lb == first {
                    var j = 1
                    var matched = true
                    while j < qn {
                        let db = doc[i + j]
                        if (caseSensitive ? db : lowerASCII(db)) != q[j] { matched = false; break }
                        j += 1
                    }
                    if matched {
                        results.append(NSRange(location: utf16, length: qn))
                        i += qn
                        utf16 += qn
                        continue
                    }
                }
                i += 1
                utf16 += 1
            } else {
                // 多字节 UTF-8 字符：整体跳过
                switch b {
                case 0xC0...0xDF: i += 2; utf16 += 1
                case 0xE0...0xEF: i += 3; utf16 += 1
                case 0xF0...0xF7: i += 4; utf16 += 2
                default:          i += 1; utf16 += 1   // 孤立续字节（理论上不会出现）
                }
            }
        }
        return results
    }

    private static func lowerASCII(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? b + 0x20 : b
    }

    private static func findViaNSString(in text: String, query: String, caseSensitive: Bool, limit: Int) -> [NSRange] {
        let ns = text as NSString
        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var results: [NSRange] = []
        var searchRange = NSRange(location: 0, length: ns.length)
        while results.count < limit {
            let r = ns.range(of: query, options: options, range: searchRange)
            if r.location == NSNotFound { break }
            results.append(r)
            let next = r.location + max(r.length, 1)
            if next >= ns.length { break }
            searchRange = NSRange(location: next, length: ns.length - next)
        }
        return results
    }

    /// highlightCap：只对前 N 个匹配上底色，束缚极端查询下的排版开销；
    /// 计数与导航仍覆盖全部匹配，当前匹配无论下标如何都会高亮。
    /// passes 按顺序叠加（后画的覆盖先画的），每个词一个颜色通道。
    struct HighlightPass {
        var matches: [NSRange]
        var current: Int
        var matchBG: NSColor
        var currentBG: NSColor
    }

    static func applyAll(_ passes: [HighlightPass], cap: Int, in tv: NSTextView, scroll: NSRange?) {
        guard let lm = tv.layoutManager, let ts = tv.textStorage else { return }
        let full = NSRange(location: 0, length: (ts.string as NSString).length)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: full)
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        for pass in passes {
            let n = min(pass.matches.count, cap)
            for i in 0..<n {
                lm.setTemporaryAttributes([.backgroundColor: pass.matchBG], forCharacterRange: pass.matches[i])
            }
            if pass.current >= 0 && pass.current < pass.matches.count {
                lm.setTemporaryAttributes([.backgroundColor: pass.currentBG, .foregroundColor: currentFG],
                                          forCharacterRange: pass.matches[pass.current])
            }
        }
        if let r = scroll { tv.scrollRangeToVisible(r) }
    }

    /// O(1) 导航：只重绘旧/新两个当前位置，避免每次跳转全量重刷
    static func moveCurrent(from old: Int, to new: Int, matches: [NSRange],
                            matchBG: NSColor, currentBG: NSColor, in tv: NSTextView) {
        guard let lm = tv.layoutManager else { return }
        if old >= 0 && old < matches.count {
            lm.setTemporaryAttributes([.backgroundColor: matchBG], forCharacterRange: matches[old])
            lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: matches[old])
        }
        if new >= 0 && new < matches.count {
            lm.setTemporaryAttributes([.backgroundColor: currentBG, .foregroundColor: currentFG],
                                      forCharacterRange: matches[new])
            tv.scrollRangeToVisible(matches[new])
        }
    }
}

// MARK: - JSON Scope Scanner ─────────────────────────────────
// 字节级迷你词法器，用于"下钻式搜索"的作用域解析：
// - 判定命中是否落在 JSON key 上，并定位其 value 的范围
// - 否则定位最近的 enclosing 容器（object/array）
// - 支持向上（父容器）/向下（当前命中的子容器）缩放作用域
//
// 所有偏移均为 UTF-16（与 NSRange / TextKit 一致）。
// 关键正确性前提：我们只识别 ASCII 结构符（{ } [ ] " \ : , 与空白），
// 它们都 < 0x80；而 UTF-8 多字节字符的所有字节均 ≥ 0x80，
// 因此逐字节扫描不可能把结构符误判进多字节字符内部。
// 扫描从"父作用域锚点"开始而非文档开头，开销被限制在作用域尺寸内。

struct MatchContext {
    var isKey = false
    var valueRange: NSRange? = nil
    var valueIsContainer = false
    var enclosing: NSRange? = nil        // 最近的 enclosing 容器
}

private struct JSONLexer {
    let buf: UnsafeBufferPointer<UInt8>
    var i = 0                            // 字节偏移
    var u16 = 0                          // UTF-16 偏移
    var inString = false
    var escaped = false
    var stack: [(UInt8, Int)] = []       // (括号字节, 起始 UTF-16)

    var atEnd: Bool { i >= buf.count }

    /// 前进一个字符（UTF-8 感知），维护字符串/容器状态。
    mutating func step() {
        guard i < buf.count else { return }
        let b = buf[i]
        if inString {
            if escaped {
                escaped = false
            } else if b == 0x5C {        // 反斜杠
                escaped = true
            } else if b == 0x22 {        // 闭引号
                inString = false
            }
            advance(b)
            return
        }
        switch b {
        case 0x22:                       // 开引号
            inString = true
        case 0x7B, 0x5B:                 // { [
            stack.append((b, u16))
        case 0x7D, 0x5D:                 // } ]
            if !stack.isEmpty { stack.removeLast() }
        default:
            break
        }
        advance(b)
    }

    /// 仅按 UTF-8 宽度前进，不解析结构（用于快速跳到锚点）。
    /// ASCII 走内联快路径（JSON 内容以 ASCII 为主），多字节才调 advance。
    mutating func skipTo(u16 target: Int) {
        while u16 < target && i < buf.count {
            let b = buf[i]
            if b < 0x80 { i += 1; u16 += 1 } else { advance(b) }
        }
    }

    /// 跳过 JSON 空白（必须在字符串外调用）。
    mutating func skipWS() {
        while i < buf.count {
            switch buf[i] {
            case 0x20, 0x09, 0x0A, 0x0D: i += 1; u16 += 1
            default: return
            }
        }
    }

    private mutating func advance(_ b: UInt8) {
        switch b {
        case 0xC0...0xDF: i += 2; u16 += 1
        case 0xE0...0xEF: i += 3; u16 += 1
        case 0xF0...0xF7: i += 4; u16 += 2
        default:          i += 1; u16 += 1
        }
    }
}

enum JSONScope {

    /// 解析命中 `match`（UTF-16 范围）在锚点 `anchor` 之后的结构上下文。
    /// anchor 必须是一个容器的开括号位置（nil 表示从文档开头扫描）。
    static func resolve(_ text: String, anchor: NSRange?, match: NSRange) -> MatchContext {
        withBytes(text) { bytes in resolveBytes(bytes, anchor: anchor, match: match) }
    }

    /// 由上级命中推导本级作用域：
    /// - 命中是 key 且 value 是容器 → 下钻到该 value
    /// - 否则 → 最近 enclosing 容器；再否则回退到父作用域
    static func derive(_ text: String, parentScope: NSRange?, match: NSRange) -> NSRange? {
        let ctx = resolve(text, anchor: parentScope, match: match)
        if ctx.isKey, ctx.valueIsContainer, let vr = ctx.valueRange { return vr }
        if let enc = ctx.enclosing { return enc }
        return parentScope
    }

    /// 向上缩放：返回直接包含 `scope` 的父容器（不越过 `universe` 边界）。
    static func parent(_ text: String, universe: NSRange?, scope: NSRange) -> NSRange? {
        let p = withBytes(text) { bytes -> NSRange? in
            var lx = JSONLexer(buf: bytes)
            if let u = universe {
                lx.skipTo(u16: u.location)
                if !lx.atEnd { lx.step() }          // 压入 universe 容器
            }
            while lx.u16 < scope.location && !lx.atEnd { lx.step() }
            guard let par = lx.stack.last else { return nil }
            let target = lx.stack.count - 1
            while lx.stack.count > target && !lx.atEnd { lx.step() }
            return NSRange(location: par.1, length: lx.u16 - par.1)
        }
        // 若父容器就是自身（scope 已等于 universe），视为不可再放大
        if let p = p, p == scope { return nil }
        return p
    }

    /// 向下缩放：返回 `scope` 内、环绕当前命中 `match` 的最深一层容器。
    static func child(_ text: String, scope: NSRange?, match: NSRange) -> NSRange? {
        withBytes(text) { bytes in
            var lx = JSONLexer(buf: bytes)
            var scopeDepth = 0
            if let s = scope {
                lx.skipTo(u16: s.location)
                if !lx.atEnd { lx.step() }
                scopeDepth = lx.stack.count
            }
            while lx.u16 < match.location && !lx.atEnd { lx.step() }
            guard lx.stack.count > scopeDepth, let kid = lx.stack.last else { return nil }
            let target = lx.stack.count - 1
            while lx.stack.count > target && !lx.atEnd { lx.step() }
            return NSRange(location: kid.1, length: lx.u16 - kid.1)
        }
    }

    // MARK: private

    private static func resolveBytes(_ bytes: UnsafeBufferPointer<UInt8>,
                                     anchor: NSRange?, match: NSRange) -> MatchContext {
        var lx = JSONLexer(buf: bytes)
        if let a = anchor {
            lx.skipTo(u16: a.location)
            if !lx.atEnd { lx.step() }              // 压入锚点容器
        }
        // 阶段一：推进到命中起点，捕获上下文
        while lx.u16 < match.location && !lx.atEnd { lx.step() }
        var inStringAtMatch = lx.inString
        // 匹配恰好落在开引号上（查询词带前导引号）→ 视为进入该字符串
        if !inStringAtMatch && !lx.atEnd && lx.buf[lx.i] == 0x22 {
            lx.step()                        // 吃掉开引号，inString=true
            inStringAtMatch = true
        }
        let stackAtMatch = lx.stack

        var ctx = MatchContext()

        if inStringAtMatch {
            // 推进到当前字符串闭合
            while lx.inString && !lx.atEnd { lx.step() }
            lx.skipWS()
            if !lx.atEnd && lx.buf[lx.i] == 0x3A {  // ':' → 是 key
                ctx.isKey = true
                lx.step()                            // 吃掉 ':'
                lx.skipWS()
                let valueStart = lx.u16
                guard !lx.atEnd else { return ctx }
                let vb = lx.buf[lx.i]
                ctx.valueIsContainer = (vb == 0x7B || vb == 0x5B)
                if ctx.valueIsContainer {
                    let depthBefore = lx.stack.count
                    lx.step()                        // 压入 value 容器
                    while lx.stack.count > depthBefore && !lx.atEnd { lx.step() }
                    ctx.valueRange = NSRange(location: valueStart, length: lx.u16 - valueStart)
                } else if vb == 0x22 {               // 字符串标面量
                    lx.step()                        // 开引号
                    while lx.inString && !lx.atEnd { lx.step() }
                    ctx.valueRange = NSRange(location: valueStart, length: lx.u16 - valueStart)
                } else {                             // 数字 / true / false / null
                    while lx.i < lx.buf.count {
                        let c = lx.buf[lx.i]
                        if c == 0x2C || c == 0x7D || c == 0x5D ||
                           c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { break }
                        lx.i += 1; lx.u16 += 1       // 均为 ASCII
                    }
                    ctx.valueRange = NSRange(location: valueStart, length: lx.u16 - valueStart)
                }
                // value 是标面量时，作用域回退到包含该 key 的容器
                if !ctx.valueIsContainer {
                    ctx.enclosing = drainEnclosing(&lx, stackAtMatch)
                }
            } else {
                // 是某个 value 字符串 → 取最近 enclosing 容器
                ctx.enclosing = drainEnclosing(&lx, stackAtMatch)
            }
        } else {
            // 命中落在数字/字面量上 → 取最近 enclosing 容器
            ctx.enclosing = drainEnclosing(&lx, stackAtMatch)
        }
        return ctx
    }

    /// 继续推进直到 stackAtMatch 的最内层容器闭合，返回其范围。
    private static func drainEnclosing(_ lx: inout JSONLexer, _ stackAtMatch: [(UInt8, Int)]) -> NSRange? {
        guard let top = stackAtMatch.last else { return nil }
        let target = stackAtMatch.count - 1
        while lx.stack.count > target && !lx.atEnd { lx.step() }
        return NSRange(location: top.1, length: lx.u16 - top.1)
    }

    private static func withBytes<T>(_ s: String, _ body: (UnsafeBufferPointer<UInt8>) -> T) -> T {
        if let r = s.utf8.withContiguousStorageIfAvailable(body) { return r }
        let bytes = Array(s.utf8)
        return bytes.withUnsafeBufferPointer(body)
    }
}

struct EditorPane: NSViewRepresentable {
    let doc: DocRef
    let editable: Bool
    var onLengthChange: ((Int) -> Void)? = nil

    static let editorBG  = NSColor(srgbRed: 0.102, green: 0.106, blue: 0.149, alpha: 1)
    static let editorFG  = NSColor(srgbRed: 0.753, green: 0.792, blue: 0.961, alpha: 1)
    static let editorSel = NSColor(srgbRed: 0.200, green: 0.275, blue: 0.486, alpha: 0.9)

    func makeCoordinator() -> Coordinator { Coordinator(onLengthChange: onLengthChange) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.backgroundColor = Self.editorBG

        let tv = NSTextView()
        tv.isEditable = editable
        tv.isSelectable = true
        tv.isRichText = false
        tv.allowsUndo = true
        tv.smartInsertDeleteEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = true
        tv.autoresizingMask = [.width]
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainerInset = NSSize(width: 14, height: 12)
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                 height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = false
        tv.layoutManager?.allowsNonContiguousLayout = true

        tv.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        tv.backgroundColor = Self.editorBG
        tv.textColor = Self.editorFG
        tv.insertionPointColor = Self.editorFG
        tv.selectedTextAttributes = [.backgroundColor: Self.editorSel]

        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.usesFindBar = editable                 // 输出区让出 ⌘F 给自定义搜索
        tv.isIncrementalSearchingEnabled = editable

        tv.delegate = context.coordinator
        scroll.documentView = tv
        doc.textView = tv
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        // NSTextView 是唯一数据源，SwiftUI 侧无需回写
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let onLengthChange: ((Int) -> Void)?
        init(onLengthChange: ((Int) -> Void)?) { self.onLengthChange = onLengthChange }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            onLengthChange?((tv.string as NSString).length)   // O(1)
        }
    }
}

// MARK: - Multi-term Search Model ────────────────────────────
// 多关键词下钻搜索：每个词一行、一色；除首词外，每个词的作用域
// 由"上一词当前命中"圈定（key → 其 value 结构；否则 → 最近容器），
// 并随上一词的导航自动移动（联动）。作用域可手动向上/向下缩放。

struct TermPalette {
    let matchBG: NSColor        // 普通命中底色
    let currentBG: NSColor      // 当前命中底色
    let accent: Color           // SwiftUI 强调色（圆点/按钮）
}

struct SearchTerm: Identifiable {
    let id = UUID()
    var query = ""
    var caseSensitive = false
    let colorIndex: Int
    var scope: NSRange? = nil          // nil = 全文（仅首词）；length==0 = 空范围
    var matches: [NSRange] = []
    var currentIndex = -1
}

// MARK: - ViewModel ──────────────────────────────────────────

@MainActor
final class ViewModel: ObservableObject {
    let input = DocRef()
    let output = DocRef()

    @Published var inputLength = 0
    @Published var outputLength = 0
    @Published var errorMessage: String?
    @Published var statusMessage: String?
    @Published var stats: JSONStats?
    @Published var elapsedMs: Double?

    private var generation = 0

    // MARK: search state（多关键词下钻）
    @Published var showSearch = false
    @Published var terms: [SearchTerm] = [SearchTerm(colorIndex: 0)]

    static let maxTerms = 6
    static let palette: [TermPalette] = [
        TermPalette(matchBG: NSColor(calibratedRed: 0.95, green: 0.85, blue: 0.35, alpha: 0.26),
                    currentBG: NSColor(calibratedRed: 1.00, green: 0.72, blue: 0.20, alpha: 0.85),
                    accent: Color(red: 0.95, green: 0.80, blue: 0.35)),
        TermPalette(matchBG: NSColor(calibratedRed: 0.49, green: 0.81, blue: 1.00, alpha: 0.24),
                    currentBG: NSColor(calibratedRed: 0.30, green: 0.72, blue: 1.00, alpha: 0.85),
                    accent: Color(red: 0.49, green: 0.81, blue: 1.00)),
        TermPalette(matchBG: NSColor(calibratedRed: 0.62, green: 0.81, blue: 0.42, alpha: 0.24),
                    currentBG: NSColor(calibratedRed: 0.50, green: 0.78, blue: 0.28, alpha: 0.85),
                    accent: Color(red: 0.62, green: 0.81, blue: 0.42)),
        TermPalette(matchBG: NSColor(calibratedRed: 0.73, green: 0.60, blue: 0.97, alpha: 0.24),
                    currentBG: NSColor(calibratedRed: 0.64, green: 0.48, blue: 0.95, alpha: 0.85),
                    accent: Color(red: 0.73, green: 0.60, blue: 0.97)),
        TermPalette(matchBG: NSColor(calibratedRed: 1.00, green: 0.62, blue: 0.39, alpha: 0.24),
                    currentBG: NSColor(calibratedRed: 1.00, green: 0.52, blue: 0.22, alpha: 0.85),
                    accent: Color(red: 1.00, green: 0.62, blue: 0.39)),
        TermPalette(matchBG: NSColor(calibratedRed: 0.97, green: 0.46, blue: 0.56, alpha: 0.24),
                    currentBG: NSColor(calibratedRed: 0.95, green: 0.34, blue: 0.48, alpha: 0.85),
                    accent: Color(red: 0.97, green: 0.46, blue: 0.56)),
    ]

    private let searchLimit = 20000        // 计数上限
    private let highlightCap = 3000        // 每词背景高亮上限（束缚排版开销）
    private var searchTask: Task<Void, Never>?
    private var searchGen = 0              // 防止后台搜索结果乱序/陈旧

    func beautify() { perform { try JSONEngine.beautify($0) } }
    func compress() { perform { try JSONEngine.compress($0) } }
    func unescape() { perform { JSONEngine.unescape($0) } }
    func escape()   { perform { (JSONEngine.escape($0), nil) } }

    /// 解析在后台线程执行，主线程只做结果落屏，大文件不卡 UI
    private func perform(_ op: @escaping (String) throws -> (String, JSONStats?)) {
        let src = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else {
            errorMessage = "输入为空 — 请先粘贴 JSON"
            statusMessage = nil
            stats = nil
            elapsedMs = nil
            output.set("")
            outputLength = 0
            return
        }
        errorMessage = nil
        generation += 1
        let gen = generation
        let t0 = CFAbsoluteTimeGetCurrent()

        Task.detached(priority: .userInitiated) {
            do {
                let (text, st) = try op(src)
                let len = (text as NSString).length
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                await MainActor.run {
                    guard gen == self.generation else { return }
                    self.output.set(text)
                    self.outputLength = len
                    self.stats = st
                    self.elapsedMs = ms
                    self.statusMessage = "完成"
                    self.refreshSearchAfterOutputChange()
                }
            } catch {
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                await MainActor.run {
                    guard gen == self.generation else { return }
                    self.errorMessage = error.localizedDescription
                    self.statusMessage = nil
                    self.stats = nil
                    self.elapsedMs = ms
                    self.output.set("")
                    self.outputLength = 0
                }
            }
        }
    }

    func copyOutput() {
        let text = output.text
        guard !text.isEmpty else { statusMessage = "无输出可复制"; return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusMessage = "已复制到剪贴板"
    }

    func feedBack() {
        let text = output.text
        guard !text.isEmpty else { return }
        input.set(text)
        inputLength = (text as NSString).length
        statusMessage = "已将输出填入输入"
    }

    func clearAll() {
        input.set("")
        output.set("")
        inputLength = 0
        outputLength = 0
        errorMessage = nil
        statusMessage = nil
        stats = nil
        elapsedMs = nil
        terms = [SearchTerm(colorIndex: 0)]
    }

    // MARK: search（多关键词下钻）

    func toggleSearch() {
        showSearch.toggle()
        if showSearch {
            if terms.contains(where: { !$0.query.isEmpty }) {
                runCascade(from: 0, deriveFirstScope: true, scroll: false)
            }
        } else {
            searchGen += 1
            if let tv = output.textView { TextHighlighter.clear(tv) }
        }
    }

    /// 输入防抖：大文档下避免每个字符都全量检索
    func onQueryChanged(_ id: UUID) {
        searchTask?.cancel()
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard let self, !Task.isCancelled,
                  let i = self.terms.firstIndex(where: { $0.id == id }) else { return }
            // 输入不重推作用域（保留手动缩放），仅重算本级及下游
            self.runCascade(from: i, deriveFirstScope: false, scroll: false)
        }
    }

    /// 级联重算：terms[start...] 的作用域与匹配。
    /// - deriveFirstScope=true：重推 terms[start] 的作用域（上一词导航/输出刷新时）
    /// - deriveFirstScope=false：保留 terms[start] 现有作用域（本级输入/缩放时）
    /// 全程后台线程，主线程只落屏；searchGen 丢弃陈旧结果。
    func runCascade(from start: Int, deriveFirstScope: Bool, scroll: Bool) {
        guard start < terms.count else { return }
        searchGen += 1
        let gen = searchGen
        let snapshot = output.snapshot          // 不可变快照，跨线程零拷贝
        var t = terms                            // 结构体数组，COW，拷贝廉价
        let limit = searchLimit
        let palette = Self.palette               // 主线程捕获，避免跨 actor 访问

        Task.detached(priority: .userInitiated) {
            var i = start
            while i < t.count {
                // 1) 作用域
                let keepScope = (i == start) && !deriveFirstScope && (i == 0 || t[i].scope != nil)
                if !keepScope {
                    if i == 0 {
                        t[i].scope = nil
                    } else if let m = Self.currentMatch(of: t[i - 1]) {
                        t[i].scope = JSONScope.derive(snapshot, parentScope: t[i - 1].scope, match: m)
                    } else {
                        t[i].scope = NSRange(location: 0, length: 0)   // 上级无命中 → 空范围
                    }
                }
                // 2) 匹配
                let q = t[i].query
                if q.isEmpty {
                    t[i].matches = []
                    t[i].currentIndex = -1
                } else {
                    t[i].matches = Self.findInScope(snapshot, scope: t[i].scope, query: q,
                                                    caseSensitive: t[i].caseSensitive, limit: limit)
                    t[i].currentIndex = t[i].matches.isEmpty ? -1 : 0
                }
                i += 1
            }
            await MainActor.run {
                guard gen == self.searchGen else { return }
                self.terms = t
                var scrollRange: NSRange? = nil
                if scroll, start < t.count,
                   t[start].currentIndex >= 0, t[start].currentIndex < t[start].matches.count {
                    scrollRange = t[start].matches[t[start].currentIndex]
                }
                self.applyAllHighlights(palette: palette, scroll: scrollRange)
            }
        }
    }

    /// 导航某词的当前命中。本级高亮 O(1) 即时反馈，下游作用域后台级联。
    func navigate(_ id: UUID, delta: Int) {
        guard let idx = terms.firstIndex(where: { $0.id == id }),
              !terms[idx].matches.isEmpty else { return }
        let n = terms[idx].matches.count
        let old = terms[idx].currentIndex
        terms[idx].currentIndex = ((terms[idx].currentIndex + delta) % n + n) % n
        if let tv = output.textView {
            let c = Self.palette[terms[idx].colorIndex]
            TextHighlighter.moveCurrent(from: old, to: terms[idx].currentIndex,
                                        matches: terms[idx].matches,
                                        matchBG: c.matchBG, currentBG: c.currentBG, in: tv)
        }
        if idx + 1 < terms.count {
            runCascade(from: idx + 1, deriveFirstScope: true, scroll: true)
        }
    }

    func toggleCase(_ id: UUID) {
        guard let idx = terms.firstIndex(where: { $0.id == id }) else { return }
        terms[idx].caseSensitive.toggle()
        runCascade(from: idx, deriveFirstScope: false, scroll: false)
    }

    @discardableResult
    func addTerm() -> UUID? {
        guard terms.count < Self.maxTerms else { return nil }
        let term = SearchTerm(colorIndex: terms.count % Self.palette.count)
        terms.append(term)
        runCascade(from: terms.count - 1, deriveFirstScope: true, scroll: false)
        return term.id
    }

    func removeTerm(_ id: UUID) {
        guard terms.count > 1, let idx = terms.firstIndex(where: { $0.id == id }) else { return }
        terms.remove(at: idx)
        if idx < terms.count {
            runCascade(from: idx, deriveFirstScope: true, scroll: false)
        } else {
            applyAllHighlights(palette: Self.palette, scroll: nil)
        }
    }

    /// 向上缩放：作用域扩大到父容器（不越过上一词的作用域边界）。
    func zoomOut(_ id: UUID) {
        guard let idx = terms.firstIndex(where: { $0.id == id }), idx > 0,
              let scope = terms[idx].scope, scope.length > 0 else { return }
        let universe = terms[idx - 1].scope
        let snapshot = output.snapshot
        searchGen += 1
        let gen = searchGen
        Task.detached(priority: .userInitiated) {
            let parent = JSONScope.parent(snapshot, universe: universe, scope: scope)
            await MainActor.run {
                guard gen == self.searchGen,
                      let i = self.terms.firstIndex(where: { $0.id == id }),
                      let p = parent, p != self.terms[i].scope else { return }
                self.terms[i].scope = p
                self.runCascade(from: i, deriveFirstScope: false, scroll: true)
            }
        }
    }

    /// 向下缩放：作用域缩小到环绕当前命中的下一层容器。
    func zoomIn(_ id: UUID) {
        guard let idx = terms.firstIndex(where: { $0.id == id }), idx > 0,
              let scope = terms[idx].scope, scope.length > 0,
              let m = Self.currentMatch(of: terms[idx]) else { return }
        let snapshot = output.snapshot
        searchGen += 1
        let gen = searchGen
        Task.detached(priority: .userInitiated) {
            let child = JSONScope.child(snapshot, scope: scope, match: m)
            await MainActor.run {
                guard gen == self.searchGen,
                      let i = self.terms.firstIndex(where: { $0.id == id }),
                      let c = child, c.length > 0, c != self.terms[i].scope else { return }
                self.terms[i].scope = c
                self.runCascade(from: i, deriveFirstScope: false, scroll: true)
            }
        }
    }

    // MARK: search helpers

    func countText(for term: SearchTerm) -> String {
        guard !term.query.isEmpty else { return "" }
        if term.matches.isEmpty { return "无匹配" }
        let total = term.matches.count >= searchLimit ? "\(searchLimit)+" : "\(term.matches.count)"
        return "\(term.currentIndex + 1)/\(total)"
    }

    func scopeLabel(for term: SearchTerm) -> String {
        guard let s = term.scope else { return "全文" }
        if s.length == 0 { return "空范围" }
        let ns = output.snapshot as NSString
        guard s.location < ns.length else { return "范围" }
        switch ns.character(at: s.location) {
        case 0x7B: return "object"
        case 0x5B: return "array"
        default:   return "value"
        }
    }

    func canZoomOut(_ id: UUID) -> Bool {
        guard let idx = terms.firstIndex(where: { $0.id == id }), idx > 0,
              let s = terms[idx].scope, s.length > 0 else { return false }
        return s != terms[idx - 1].scope
    }

    func canZoomIn(_ id: UUID) -> Bool {
        guard let idx = terms.firstIndex(where: { $0.id == id }), idx > 0,
              let s = terms[idx].scope, s.length > 0 else { return false }
        return terms[idx].currentIndex >= 0
    }

    nonisolated private static func currentMatch(of term: SearchTerm) -> NSRange? {
        guard term.currentIndex >= 0, term.currentIndex < term.matches.count else { return nil }
        return term.matches[term.currentIndex]
    }

    /// 在作用域内检索。nil=全文；否则截取子串（O(作用域)）后检索并回填绝对偏移。
    nonisolated private static func findInScope(_ text: String, scope: NSRange?, query: String,
                                    caseSensitive: Bool, limit: Int) -> [NSRange] {
        guard let scope = scope else {
            return TextHighlighter.findMatches(in: text, query: query,
                                               caseSensitive: caseSensitive, limit: limit)
        }
        guard scope.length > 0 else { return [] }
        let ns = text as NSString
        let clipped = NSIntersectionRange(scope, NSRange(location: 0, length: ns.length))
        guard clipped.length > 0 else { return [] }
        let sub = ns.substring(with: clipped)
        let local = TextHighlighter.findMatches(in: sub, query: query,
                                                caseSensitive: caseSensitive, limit: limit)
        return local.map { NSRange(location: $0.location + clipped.location, length: $0.length) }
    }

    private func applyAllHighlights(palette: [TermPalette], scroll: NSRange?) {
        guard let tv = output.textView else { return }
        var passes: [TextHighlighter.HighlightPass] = []
        for term in terms where !term.query.isEmpty {
            let c = palette[term.colorIndex]
            passes.append(.init(matches: term.matches, current: term.currentIndex,
                                matchBG: c.matchBG, currentBG: c.currentBG))
        }
        TextHighlighter.applyAll(passes, cap: highlightCap, in: tv, scroll: scroll)
    }

    private func refreshSearchAfterOutputChange() {
        if showSearch && terms.contains(where: { !$0.query.isEmpty }) {
            runCascade(from: 0, deriveFirstScope: true, scroll: false)
        } else {
            searchGen += 1
            for i in terms.indices {
                terms[i].matches = []
                terms[i].currentIndex = -1
                if i > 0 { terms[i].scope = nil }     // 旧文本的范围已失效
            }
        }
    }
}

// MARK: - Views ──────────────────────────────────────────────

private let tintBlue   = Color(red: 0.478, green: 0.635, blue: 0.969)
private let tintOrange = Color(red: 1.000, green: 0.620, blue: 0.392)
private let tintGreen  = Color(red: 0.620, green: 0.808, blue: 0.416)
private let tintPurple = Color(red: 0.733, green: 0.604, blue: 0.969)
private let tintTeal   = Color(red: 0.490, green: 0.812, blue: 1.000)
private let tintRed    = Color(red: 0.969, green: 0.463, blue: 0.557)

struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

struct ActionButton: View {
    let title: String
    let icon: String
    let tint: Color
    var key: KeyEquivalent? = nil
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .foregroundColor(tint)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(tint.opacity(hovering ? 0.22 : 0.11))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(tint.opacity(hovering ? 0.55 : 0.28), lineWidth: 1)
            )
        }
        .buttonStyle(PressScaleStyle())
        .keyboardShortcut(key.map { KeyboardShortcut($0, modifiers: .command) })
        .onHover { h in
            withAnimation(.easeOut(duration: 0.12)) { hovering = h }
        }
        .help(key.map { "\(title)（⌘\($0.character.uppercased())）" } ?? title)
    }
}

struct ContentView: View {
    @StateObject private var vm = ViewModel()
    @FocusState private var focusedTerm: UUID?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            toolbar
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            Divider()

            HSplitView {
                inputPane.frame(minWidth: 300)
                outputPane.frame(minWidth: 300)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()
            statusBar
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
        }
        .frame(minWidth: 780, minHeight: 500)
        .onAppear {
            OpenWindowBridge.shared.open = { openWindow(id: "main") }
        }
    }

    // MARK: toolbar

    private var toolbar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.accentColor.opacity(0.14))
                    Image(systemName: "curlybraces")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.accentColor)
                }
                .frame(width: 26, height: 26)

                VStack(alignment: .leading, spacing: 1) {
                    Text("JSON Tool")
                        .font(.system(size: 13, weight: .bold))
                    Text("本地流式处理 · 保留键序")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
            }

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(width: 1, height: 20)

            ActionButton(title: "美化", icon: "wand.and.stars", tint: tintBlue, key: "1") { vm.beautify() }
            ActionButton(title: "压缩", icon: "arrow.down.right.and.arrow.up.left", tint: tintOrange, key: "2") { vm.compress() }
            ActionButton(title: "去转义", icon: "lock.open", tint: tintGreen, key: "3") { vm.unescape() }
            ActionButton(title: "加转义", icon: "lock", tint: tintPurple, key: "4") { vm.escape() }

            Spacer()

            ActionButton(title: "复制结果", icon: "doc.on.doc", tint: tintTeal) { vm.copyOutput() }
            ActionButton(title: "清空", icon: "trash", tint: tintRed) { vm.clearAll() }
        }
    }

    // MARK: panes

    private var inputPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 10))
                Text("输入")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(.secondary)

            ZStack(alignment: .topLeading) {
                editorChrome {
                    EditorPane(doc: vm.input, editable: true) { vm.inputLength = $0 }
                }
                if vm.inputLength == 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("粘贴 JSON 到这里")
                            .font(.system(size: 13, weight: .medium))
                        Text("支持超大文件 · ⌘F 搜索 · ⌘Z 撤销")
                            .font(.system(size: 11))
                    }
                    .foregroundColor(.white.opacity(0.28))
                    .padding(.top, 16)
                    .padding(.leading, 20)
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private var outputPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "doc.text")
                    .font(.system(size: 10))
                Text("输出")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                if let st = vm.stats {
                    Text("对象 \(st.objects) · 数组 \(st.arrays) · 字符串 \(st.strings) · 数字 \(st.numbers) · 深度 \(st.maxDepth)")
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
                if !vm.output.text.isEmpty {
                    Button(action: { vm.feedBack() }) {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.uturn.backward")
                            Text("输出→输入")
                        }
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("把输出结果填回输入框，便于连续操作")
                }
                Button(action: { vm.toggleSearch() }) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(vm.showSearch ? tintBlue : .secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("f", modifiers: .command)
                .help("在结果中搜索（⌘F）")
            }

            if vm.showSearch {
                searchBar
            }

            editorChrome {
                EditorPane(doc: vm.output, editable: false)
            }
        }
        .onChange(of: vm.showSearch) { _, show in
            if show {
                DispatchQueue.main.async { focusedTerm = vm.terms.first?.id }
            }
        }
    }

    private var searchBar: some View {
        VStack(spacing: 5) {
            ForEach($vm.terms) { $term in
                SearchTermRow(term: $term,
                              vm: vm,
                              index: vm.terms.firstIndex(where: { $0.id == term.id }) ?? 0,
                              focusedTerm: $focusedTerm)
            }

            HStack(spacing: 8) {
                Button(action: {
                    if let newId = vm.addTerm() {
                        DispatchQueue.main.async { focusedTerm = newId }
                    }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus").font(.system(size: 9, weight: .semibold))
                        Text("添加关键词").font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(vm.terms.count < ViewModel.maxTerms ? tintBlue : .secondary)
                }
                .buttonStyle(.plain)
                .disabled(vm.terms.count >= ViewModel.maxTerms)
                .help("在上一词命中的结构内继续搜索（最多 \(ViewModel.maxTerms) 层）")

                Text("下一层自动圈定在上一层当前命中的 value 结构内，随导航联动")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.7))
                    .lineLimit(1)

                Spacer()

                Button(action: { vm.toggleSearch() }) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
                .help("关闭搜索（Esc）")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.09), lineWidth: 1))
    }

    private func editorChrome<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: EditorPane.editorBG)))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: status bar

    private var statusBar: some View {
        HStack(spacing: 8) {
            if let error = vm.errorMessage {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(.red)
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundColor(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if let status = vm.statusMessage {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(tintGreen)
                Text(statusWithElapsed(status))
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
            } else {
                Text("⌘1 美化 · ⌘2 压缩 · ⌘3 去转义 · ⌘4 加转义")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary.opacity(0.7))
            }

            Spacer()

            Text("输入 \(vm.inputLength.formatted())")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundColor(.secondary)
            if vm.outputLength > 0 {
                Text("输出 \(vm.outputLength.formatted())")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
        }
    }

    private func statusWithElapsed(_ status: String) -> String {
        guard let ms = vm.elapsedMs else { return status }
        let time = ms < 1000 ? String(format: "%.1f ms", ms) : String(format: "%.2f s", ms / 1000)
        return "\(status) · \(time)"
    }
}

// MARK: - Search Term Row ────────────────────────────────────

struct SearchTermRow: View {
    @Binding var term: SearchTerm
    @ObservedObject var vm: ViewModel
    let index: Int
    @FocusState.Binding var focusedTerm: UUID?

    private var color: TermPalette { ViewModel.palette[term.colorIndex] }

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(color.accent)
                .frame(width: 8, height: 8)

            TextField(index == 0 ? "在结果中搜索" : "在上级命中的结构内搜索", text: $term.query)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .focused($focusedTerm, equals: term.id)
                .onSubmit { vm.navigate(term.id, delta: 1) }
                .onChange(of: term.query) { _, _ in vm.onQueryChanged(term.id) }

            Text(vm.countText(for: term))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundColor(term.query.isEmpty ? .secondary
                                 : (term.matches.isEmpty ? tintRed : .secondary))
                .frame(minWidth: 52, alignment: .trailing)

            if index > 0 {
                scopeChip
            }

            Button(action: { vm.toggleCase(term.id) }) {
                Text("Aa")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(term.caseSensitive ? color.accent : .secondary)
            }
            .buttonStyle(.plain)
            .help("区分大小写")

            Button(action: { vm.navigate(term.id, delta: -1) }) {
                Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(term.matches.isEmpty)
            .help("上一个匹配")

            Button(action: { vm.navigate(term.id, delta: 1) }) {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(term.matches.isEmpty)
            .help("下一个匹配（Enter）")

            Button(action: { vm.removeTerm(term.id) }) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(vm.terms.count <= 1)
            .help("删除此关键词")
        }
        .padding(.vertical, 1)
    }

    /// 作用域胶囊：⌃ 扩大到父级 · 类型标签 · ⌄ 缩小到当前命中的子结构
    private var scopeChip: some View {
        HStack(spacing: 4) {
            Button(action: { vm.zoomOut(term.id) }) {
                Image(systemName: "minus.magnifyingglass").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(!vm.canZoomOut(term.id))
            .help("扩大作用域到父级容器")

            Text(vm.scopeLabel(for: term))
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(color.accent)

            Button(action: { vm.zoomIn(term.id) }) {
                Image(systemName: "plus.magnifyingglass").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .disabled(!vm.canZoomIn(term.id))
            .help("缩小作用域到当前命中的下一层容器")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.accent.opacity(0.12)))
        .overlay(Capsule().stroke(color.accent.opacity(0.3), lineWidth: 1))
        .help("当前作用域（上级命中的 value 结构），可手动缩放")
    }
}

// MARK: - App ────────────────────────────────────────────────

/// AppDelegate 无法直接拿到 View 的 @Environment，
/// 由 ContentView 在 onAppear 时把 openWindow 动作注册到这里。
final class OpenWindowBridge {
    static let shared = OpenWindowBridge()
    var open: (() -> Void)?
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 右键 Dock 图标 → 在默认菜单顶部追加"新建窗口"，点击才开新窗口（多开）。
    /// 左键点击图标保持系统默认行为（聚焦/激活），不自动开窗。
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let item = NSMenuItem(title: "新建窗口", action: #selector(dockNewWindow(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc private func dockNewWindow(_ sender: Any?) {
        OpenWindowBridge.shared.open?()
    }
}

@main
struct JSONToolApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("JSON Tool", id: "main") {
            ContentView()
        }
        .defaultSize(width: 980, height: 640)
    }
}
