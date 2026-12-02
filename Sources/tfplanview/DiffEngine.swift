import Foundation

// MARK: - Low-level token/line diffing

enum Edit: Hashable {
    case equal(a: Int, b: Int)
    case delete(a: Int)
    case insert(b: Int)
}

/// Word-level diffing used to highlight the changed runs inside a changed line,
/// plus plain LCS over line arrays used to align the two resource panes.
enum DiffEngine {

    private static let tokenProductCap = 120_000
    private static let lineProductCap = 1_500_000

    /// Returns (left segments, right segments) with equal/deleted/inserted tagging.
    static func wordDiff(_ left: String, _ right: String) -> ([WordSegment], [WordSegment]) {
        let ta = tokenize(left)
        let tb = tokenize(right)
        if ta.isEmpty && tb.isEmpty { return ([], []) }

        if Double(ta.count) * Double(tb.count) > Double(tokenProductCap) {
            return ([WordSegment(text: left, kind: .deleted)],
                    [WordSegment(text: right, kind: .inserted)])
        }

        var leftSegs: [WordSegment] = []
        var rightSegs: [WordSegment] = []
        for edit in lcsEdits(ta, tb) {
            switch edit {
            case .equal(let i, let j):
                append(&leftSegs, WordSegment(text: ta[i], kind: .equal))
                append(&rightSegs, WordSegment(text: tb[j], kind: .equal))
            case .delete(let i):
                append(&leftSegs, WordSegment(text: ta[i], kind: .deleted))
            case .insert(let j):
                append(&rightSegs, WordSegment(text: tb[j], kind: .inserted))
            }
        }
        return (leftSegs, rightSegs)
    }

    /// LCS over the two line arrays, with a naive prefix/suffix alignment when
    /// the documents are too big for the O(n·m) table.
    static func lineEdits(_ a: [String], _ b: [String]) -> [Edit] {
        if Double(a.count) * Double(b.count) > Double(lineProductCap) {
            return naiveEdits(a, b)
        }
        return lcsEdits(a, b)
    }

    /// Classic LCS back-tracking. Prefer delete on ties so changed pairs line up
    /// with the added block that follows the deleted one.
    static func lcsEdits(_ a: [String], _ b: [String]) -> [Edit] {
        let n = a.count, m = b.count
        var table = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                if a[i] == b[j] {
                    table[i][j] = table[i + 1][j + 1] + 1
                } else {
                    table[i][j] = max(table[i + 1][j], table[i][j + 1])
                }
            }
        }
        var edits: [Edit] = []
        var i = 0, j = 0
        while i < n && j < m {
            if a[i] == b[j] { edits.append(.equal(a: i, b: j)); i += 1; j += 1 }
            else if table[i + 1][j] >= table[i][j + 1] { edits.append(.delete(a: i)); i += 1 }
            else { edits.append(.insert(b: j)); j += 1 }
        }
        while i < n { edits.append(.delete(a: i)); i += 1 }
        while j < m { edits.append(.insert(b: j)); j += 1 }
        return edits
    }

    /// Fallback alignment: keep the common prefix/suffix, treat the middle as
    /// one big remove + one big insert.
    private static func naiveEdits(_ a: [String], _ b: [String]) -> [Edit] {
        var lo = 0
        while lo < a.count, lo < b.count, a[lo] == b[lo] { lo += 1 }
        var hi = 0
        while hi < a.count - lo, hi < b.count - lo,
              a[a.count - 1 - hi] == b[b.count - 1 - hi] { hi += 1 }
        var edits: [Edit] = []
        for i in 0..<lo { edits.append(.equal(a: i, b: i)) }
        for i in lo..<(a.count - hi) { edits.append(.delete(a: i)) }
        for j in lo..<(b.count - hi) { edits.append(.insert(b: j)) }
        for k in 0..<hi { edits.append(.equal(a: a.count - hi + k, b: b.count - hi + k)) }
        return edits
    }

    /// Appends a segment, merging with the previous one when the kind matches.
    private static func append(_ segs: inout [WordSegment], _ seg: WordSegment) {
        if let last = segs.last, last.kind == seg.kind {
            segs[segs.count - 1] = WordSegment(text: last.text + seg.text, kind: seg.kind)
        } else {
            segs.append(seg)
        }
    }

    private enum TokType { case word, space, other }

    private static func type(of scalar: Unicode.Scalar) -> TokType {
        if CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-")).contains(scalar) { return .word }
        if scalar == " " || scalar == "\t" { return .space }
        return .other
    }

    /// Splits a line into runs of word characters, whitespace runs and single punctuation glyphs.
    static func tokenize(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var curType: TokType?
        for scalar in s.unicodeScalars {
            let t = type(of: scalar)
            if let ct = curType, ct != t {
                out.append(cur)
                cur = ""
            }
            curType = t
            cur.unicodeScalars.append(scalar)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}
