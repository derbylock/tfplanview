import Foundation

// MARK: - Aligned diff row model (shared by the renderer)

enum SegKind: Hashable { case equal, deleted, inserted }

/// A run of characters within a line, tagged for word-level highlighting.
struct WordSegment: Hashable {
    let text: String
    let kind: SegKind
}

enum SideKind: Hashable { case equal, added, deleted, changed, empty }

/// One side (left = old config, right = new config) of an aligned diff row.
struct DiffSide: Hashable {
    let lineNumber: Int?          // nil for a filler/blank side
    let segments: [WordSegment]   // word-level highlighting
    let kind: SideKind

    var text: String { segments.map { $0.text }.joined() }

    static let empty = DiffSide(lineNumber: nil, segments: [], kind: .empty)

    /// A side without word-level highlighting: whole added/deleted lines carry
    /// no character diff, so they show only the soft row background — the word
    /// highlight is reserved for the changed runs inside changed lines.
    static func plain(_ line: Int?, _ text: String, _ side: SideKind) -> DiffSide {
        DiffSide(lineNumber: line,
                 segments: text.isEmpty ? [] : [WordSegment(text: text, kind: .equal)],
                 kind: side)
    }
}

enum RowKind: Hashable { case equal, changed, leftOnly, rightOnly, gap }

/// An aligned pair of lines shown side by side, or a "⋯ N unchanged lines" separator.
struct DiffRow: Hashable {
    let left: DiffSide
    let right: DiffSide
    let kind: RowKind
    var gapText: String? = nil
}

// MARK: - Options

struct DiffOptions: Hashable {
    var onlyChangedLines = true   // fold unchanged runs into "⋯ N unchanged lines"
    var ignoreWhitespace = false  // demote whitespace-only line pairs to equal
}

// MARK: - Built document

/// One contiguous change block (changed / left-only / right-only rows).
struct ChangeBlock: Hashable {
    let kind: RowKind            // .changed, .leftOnly or .rightOnly
    let startRow: Int
    let endRow: Int              // inclusive
}

/// The rendered side-by-side content of one resource (or the Outputs pseudo-node).
struct BuiltDoc: Hashable {
    let rows: [DiffRow]
    let changeBlocks: [ChangeBlock]
    let flowGroups: [NSRange]    // row-index ranges that share one flow ribbon
    let changedCount: Int        // rows with a paired old→new change
    let addedCount: Int          // right-only rows
    let removedCount: Int        // left-only rows
    let oldLineCount: Int
    let newLineCount: Int

    var changeCount: Int { changedCount + addedCount + removedCount }
}

/// Aligns the rendered old/new text of one resource into side-by-side rows.
enum DocDiff {

    /// Context lines kept on each side when folding unchanged runs.
    private static let foldContext = 3

    static func build(old: [String], new: [String], options: DiffOptions) -> BuiltDoc {
        var rows = align(old: old, new: new, options: options)
        if options.onlyChangedLines {
            rows = fold(rows)
        }
        let blocks = changeBlocks(in: rows)
        let groups = flowGroups(for: blocks)

        var changed = 0, added = 0, removed = 0
        for row in rows {
            switch row.kind {
            case .changed:  changed += 1
            case .rightOnly: added += 1
            case .leftOnly:  removed += 1
            default: break
            }
        }
        return BuiltDoc(rows: rows, changeBlocks: blocks, flowGroups: groups,
                        changedCount: changed, addedCount: added, removedCount: removed,
                        oldLineCount: old.count, newLineCount: new.count)
    }

    // MARK: - Line edits → aligned rows

    private static func align(old: [String], new: [String], options: DiffOptions) -> [DiffRow] {
        let edits = DiffEngine.lineEdits(old, new)
        var rows: [DiffRow] = []
        var oldNo = 1, newNo = 1
        var i = 0

        while i < edits.count {
            switch edits[i] {
            case .equal(let a, _):
                let text = old[a]
                rows.append(DiffRow(left: .plain(oldNo, text, .equal),
                                    right: .plain(newNo, text, .equal),
                                    kind: .equal))
                oldNo += 1; newNo += 1; i += 1

            case .delete, .insert:
                var dels: [String] = []
                var inss: [String] = []
                while i < edits.count, case .delete(let a) = edits[i] { dels.append(old[a]); i += 1 }
                while i < edits.count, case .insert(let b) = edits[i] { inss.append(new[b]); i += 1 }
                rows.append(contentsOf: pair(deletes: dels, inserts: inss,
                                             oldNo: &oldNo, newNo: &newNo,
                                             ignoreWhitespace: options.ignoreWhitespace))
            }
        }
        return rows
    }

    /// Pairs a delete run against an insert run: matched positions become changed
    /// rows (with word diff), leftovers become left-only / right-only rows.
    private static func pair(deletes dels: [String], inserts inss: [String],
                             oldNo: inout Int, newNo: inout Int,
                             ignoreWhitespace: Bool) -> [DiffRow] {
        var rows: [DiffRow] = []
        let count = max(dels.count, inss.count)

        for k in 0..<count {
            let d = k < dels.count ? dels[k] : nil
            let ins = k < inss.count ? inss[k] : nil

            if let d, let ins {
                if ignoreWhitespace && collapse(d) == collapse(ins) {
                    rows.append(DiffRow(left: .plain(oldNo, d, .equal),
                                        right: .plain(newNo, ins, .equal),
                                        kind: .equal))
                } else {
                    let (ls, rs) = DiffEngine.wordDiff(d, ins)
                    rows.append(DiffRow(left: DiffSide(lineNumber: oldNo, segments: ls, kind: .changed),
                                        right: DiffSide(lineNumber: newNo, segments: rs, kind: .changed),
                                        kind: .changed))
                }
                oldNo += 1; newNo += 1
            } else if let d {
                rows.append(DiffRow(left: .plain(oldNo, d, .deleted), right: .empty, kind: .leftOnly))
                oldNo += 1
            } else if let ins {
                rows.append(DiffRow(left: .empty, right: .plain(newNo, ins, .added), kind: .rightOnly))
                newNo += 1
            }
        }
        return rows
    }

    // MARK: - Folding unchanged runs

    private static func fold(_ rows: [DiffRow]) -> [DiffRow] {
        var out: [DiffRow] = []
        var i = 0
        while i < rows.count {
            guard rows[i].kind == .equal else { out.append(rows[i]); i += 1; continue }
            var j = i
            while j < rows.count, rows[j].kind == .equal { j += 1 }
            let run = j - i
            if run <= foldContext * 2 + 1 {
                out.append(contentsOf: rows[i..<j])
            } else {
                out.append(contentsOf: rows[i..<(i + foldContext)])
                out.append(gapRow(run - foldContext * 2))
                out.append(contentsOf: rows[(j - foldContext)..<j])
            }
            i = j
        }
        return out
    }

    private static func gapRow(_ count: Int) -> DiffRow {
        let noun = count == 1 ? "line" : "lines"
        return DiffRow(left: .empty, right: .empty, kind: .gap,
                       gapText: "⋯  \(count) unchanged \(noun)")
    }

    // MARK: - Change blocks and flow groups

    private static func changeBlocks(in rows: [DiffRow]) -> [ChangeBlock] {
        var blocks: [ChangeBlock] = []
        var start = -1
        for (idx, row) in rows.enumerated() {
            let changed = row.kind == .changed || row.kind == .leftOnly || row.kind == .rightOnly
            if changed {
                if start < 0 { start = idx }
            } else if start >= 0 {
                blocks.append(ChangeBlock(kind: dominantKind(rows[start...idx - 1]),
                                          startRow: start, endRow: idx - 1))
                start = -1
            }
        }
        if start >= 0 {
            blocks.append(ChangeBlock(kind: dominantKind(rows[start...]),
                                      startRow: start, endRow: rows.count - 1))
        }
        return blocks
    }

    private static func dominantKind(_ rows: ArraySlice<DiffRow>) -> RowKind {
        var hasChanged = false, hasLeft = false, hasRight = false
        for row in rows {
            switch row.kind {
            case .changed:  hasChanged = true
            case .leftOnly: hasLeft = true
            case .rightOnly: hasRight = true
            default: break
            }
        }
        if hasChanged || (hasLeft && hasRight) { return .changed }
        return hasRight ? .rightOnly : .leftOnly
    }

    /// Neighbouring blocks separated by only a few untouched rows share one ribbon.
    private static func flowGroups(for blocks: [ChangeBlock]) -> [NSRange] {
        guard !blocks.isEmpty else { return [] }
        let threshold = 3
        var groups: [NSRange] = []
        var lo = blocks[0].startRow, hi = blocks[0].endRow
        for b in blocks.dropFirst() {
            if b.startRow - hi - 1 <= threshold {
                hi = b.endRow
            } else {
                groups.append(NSRange(location: lo, length: hi - lo + 1))
                lo = b.startRow; hi = b.endRow
            }
        }
        groups.append(NSRange(location: lo, length: hi - lo + 1))
        return groups
    }

    // MARK: - Helpers

    private static func collapse(_ s: String) -> String {
        String(s.unicodeScalars
            .filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
            .map(Character.init))
    }
}
