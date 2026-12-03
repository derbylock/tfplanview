import SwiftUI
import AppKit

/// Right-hand pane: header (action, address, counts, hunk navigation) and the
/// aligned old→new diff body.
struct DetailView: View {
    let resource: TfResource
    let options: DiffOptions

    @StateObject private var model: DiffViewModel
    @State private var addressCopied = false

    /// Address as terraform understands it (the "#drift" marker is internal).
    private var plainAddress: String {
        resource.address.hasSuffix("#drift")
            ? String(resource.address.dropLast("#drift".count))
            : resource.address
    }

    init(resource: TfResource, options: DiffOptions) {
        self.resource = resource
        self.options = options
        _model = StateObject(wrappedValue: DiffViewModel(resource: resource, options: options))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            replaceBanner
            Divider()
            bodyView
        }
        .onChange(of: options) { newValue in model.rebuild(with: newValue) }
    }

    /// Replaces destroy the resource even when before and after look
    /// identical — say so, with terraform's reason when it provides one.
    @ViewBuilder
    private var replaceBanner: some View {
        if resource.action == .replaced {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .foregroundStyle(.blue)
                Text(bannerText)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.blue.opacity(0.10))
        }
    }

    private var bannerText: String {
        var text = "Will be destroyed and recreated"
        if let reason = resource.actionReason {
            text += " — \(reason)"
        }
        if !resource.replaceReasons.isEmpty {
            text += " · requires replacement: " + resource.replaceReasons.joined(separator: ", ")
        }
        return text
    }

    /// Which sides a resource actually uses: created resources show only the
    /// new pane, fully destroyed ones only the old pane; the rest is two-up.
    private var pane: PaneLayout {
        switch resource.action {
        case .created:   return .rightOnly
        case .destroyed: return .leftOnly
        default:         return .both
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: resource.action.fileSymbol)
                .foregroundStyle(resource.action.tintColor)
            Text(resource.action.label)
                .font(.callout.weight(.medium))
                .foregroundStyle(resource.action.tintColor)

            Text(resource.address)
                .font(.callout.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .help(resource.address)

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(plainAddress, forType: .string)
                addressCopied = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.2))
                    addressCopied = false
                }
            } label: {
                Image(systemName: addressCopied ? "checkmark" : "doc.on.clipboard")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(addressCopied ? "Copied!" : "Copy resource address to clipboard")

            Spacer(minLength: 12)

            if model.isBusy {
                ProgressView().controlSize(.small)
            } else if let built = model.built {
                counts(built)
                if !built.changeBlocks.isEmpty {
                    hunkNavigation(built)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }

    private func counts(_ built: BuiltDoc) -> some View {
        HStack(spacing: 8) {
            if built.addedCount > 0 {
                Text("+\(built.addedCount)").foregroundStyle(.green)
            }
            if built.changedCount > 0 {
                Text("~\(built.changedCount)").foregroundStyle(.orange)
            }
            if built.removedCount > 0 {
                Text("-\(built.removedCount)").foregroundStyle(.red)
            }
            Text("\(built.oldLineCount) → \(built.newLineCount)")
                .foregroundStyle(.tertiary)
        }
        .font(.caption.monospacedDigit())
    }

    private func hunkNavigation(_ built: BuiltDoc) -> some View {
        HStack(spacing: 4) {
            Text(hunkCounter(built))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 44)
            Button { model.goPreviousHunk() } label: { Image(systemName: "chevron.up") }
            Button { model.goNextHunk() } label: { Image(systemName: "chevron.down") }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func hunkCounter(_ built: BuiltDoc) -> String {
        let total = built.changeBlocks.count
        guard total > 0, let cur = model.currentBlock,
              let pos = built.changeBlocks.firstIndex(of: cur) else {
            return "0/\(total)"
        }
        return "\(pos + 1)/\(total)"
    }

    // MARK: - Body

    @ViewBuilder
    private var bodyView: some View {
        if model.built != nil {
            DiffScrollView(model: model, pane: pane)
        } else if let error = model.error {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 34)).foregroundStyle(.orange)
                Text("Could not render this resource").font(.headline)
                Text(error).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(40)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Diff view model

@MainActor
final class DiffViewModel: ObservableObject {
    @Published private(set) var built: BuiltDoc?
    @Published private(set) var isBusy = true
    @Published private(set) var error: String?
    @Published var currentBlock: ChangeBlock?
    @Published var scrollTarget: Int?

    private let resource: TfResource
    private var cachedDoc: ValueRenderer.DocPair?
    private var generation = 0

    init(resource: TfResource, options: DiffOptions) {
        self.resource = resource
        rebuild(with: options)
    }

    /// Renders the two documents once, then rebuilds rows whenever the options
    /// change. All heavy work runs off the main actor.
    func rebuild(with options: DiffOptions) {
        generation += 1
        let g = generation
        let resource = self.resource
        let cached = cachedDoc

        Task.detached(priority: .userInitiated) {
            let doc = cached ?? ValueRenderer.render(resource: resource)
            let built = DocDiff.build(old: doc.oldLines, new: doc.newLines, options: options)
            await MainActor.run { [weak self] in
                guard let self, self.generation == g else { return }
                self.cachedDoc = doc
                self.built = built
                self.currentBlock = built.changeBlocks.first
                self.scrollTarget = nil
                self.isBusy = false
            }
        }
    }

    func goNextHunk() {
        guard let blocks = built?.changeBlocks, !blocks.isEmpty else { return }
        let next: ChangeBlock
        if let cur = currentBlock, let idx = blocks.firstIndex(of: cur), idx + 1 < blocks.count {
            next = blocks[idx + 1]
        } else { next = blocks.first! }
        currentBlock = next
        scrollTarget = next.startRow
    }

    func goPreviousHunk() {
        guard let blocks = built?.changeBlocks, !blocks.isEmpty else { return }
        let prev: ChangeBlock
        if let cur = currentBlock, let idx = blocks.firstIndex(of: cur), idx > 0 {
            prev = blocks[idx - 1]
        } else { prev = blocks.last! }
        currentBlock = prev
        scrollTarget = prev.startRow
    }
}

// MARK: - Scrollable diff body with flow overlay

/// Which panes the resource uses; added files show one right-hand pane,
/// fully deleted ones one left-hand pane; everything else is side-by-side.
enum PaneLayout { case both, leftOnly, rightOnly }

private struct DiffScrollView: View {
    @ObservedObject var model: DiffViewModel
    let pane: PaneLayout

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(Array((model.built?.rows ?? []).enumerated()), id: \.offset) { index, row in
                        DiffRowView(row: row, pane: pane)
                            .id(index)
                            .reportFrame(index)          // publishes this row's frame
                    }
                }
                .coordinateSpace(name: "diff")
                .backgroundPreferenceValue(RowFramesKey.self) { frames in
                    // Ribbons only make sense in the two-pane layout.
                    if pane == .both, let built = model.built {
                        FlowOverlay(built: built, frames: frames)
                    }
                }
            }
            .background(Color(NSColor.textBackgroundColor))
            .onChange(of: model.scrollTarget) { target in
                if let target { withAnimation(.easeInOut(duration: 0.15)) { proxy.scrollTo(target, anchor: .center) } }
            }
        }
    }
}

// Collects each visible row's rect (in the "diff" coordinate space) keyed by index.
private struct RowFramesKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private extension View {
    func reportFrame(_ index: Int) -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: RowFramesKey.self,
                    value: [index: geo.frame(in: .named("diff"))]
                )
            }
        )
    }
}

// MARK: - Flow ribbon overlay

private struct FlowOverlay: View {
    let built: BuiltDoc
    let frames: [Int: CGRect]

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let center = width / 2
            let half = Theme.connectorWidth / 2
            let xL = center - half
            let xR = center + half

            ZStack {
                // Soft background bands behind each connected group.
                ForEach(Array(built.flowGroups.enumerated()), id: \.offset) { _, group in
                    if let rect = groupBackground(group) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.secondary.opacity(0.10))
                            .frame(width: xR - xL, height: rect.height)
                            .position(x: center, y: rect.midY)
                    }
                }
                // The ribbons themselves.
                ForEach(Array(built.changeBlocks.enumerated()), id: \.offset) { _, block in
                    if let path = ribbon(block, xL: xL, xR: xR) {
                        path.fill(color(for: block.kind))
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func color(for kind: RowKind) -> Color {
        switch kind {
        case .rightOnly: return Theme.flowAdded
        case .leftOnly:  return Theme.flowDeleted
        default:         return Theme.flowChanged
        }
    }

    private func groupBackground(_ group: NSRange) -> CGRect? {
        var top: CGFloat = .greatestFiniteMagnitude
        var bottom: CGFloat = -.greatestFiniteMagnitude
        var any = false
        for i in group.lowerBound..<(group.lowerBound + group.length) {
            guard let f = frames[i] else { continue }
            top = min(top, f.minY); bottom = max(bottom, f.maxY); any = true
        }
        guard any else { return nil }
        return CGRect(x: 0, y: top, width: 1, height: bottom - top)
    }

    /// Builds the Araxis-style ribbon polygon for one change block.
    private func ribbon(_ block: ChangeBlock, xL: CGFloat, xR: CGFloat) -> Path? {
        guard let (lt, lb) = verticalExtent(block, side: .left),
              let (rt, rb) = verticalExtent(block, side: .right) else {
            return nil
        }

        var p = Path()
        let mid = (xL + xR) / 2
        // Down the left edge, curve to the right, up the right edge, curve back.
        p.move(to: CGPoint(x: xL, y: lt))
        p.addCurve(to: CGPoint(x: xR, y: rt),
                   control1: CGPoint(x: mid, y: lt),
                   control2: CGPoint(x: mid, y: rt))
        p.addLine(to: CGPoint(x: xR, y: rb))
        p.addCurve(to: CGPoint(x: xL, y: lb),
                   control1: CGPoint(x: mid, y: rb),
                   control2: CGPoint(x: mid, y: lb))
        p.closeSubpath()
        return p
    }

    private enum Side { case left, right }

    /// Top and bottom y of the block on one side, using the rows that have
    /// content there. When a side has no content (pure add/remove), the block's
    /// rect collapses to a point at its vertical center.
    private func verticalExtent(_ block: ChangeBlock, side: Side) -> (CGFloat, CGFloat)? {
        var top: CGFloat = .greatestFiniteMagnitude
        var bottom: CGFloat = -.greatestFiniteMagnitude
        var present = false
        for i in block.startRow...block.endRow {
            guard let f = frames[i] else { continue }
            let has: Bool
            switch side {
            case .left:  has = block.kind != .rightOnly
            case .right: has = block.kind != .leftOnly
            }
            if has {
                present = true
                top = min(top, f.minY); bottom = max(bottom, f.maxY)
            }
        }
        if present { return (top, bottom) }
        var t = CGFloat.greatestFiniteMagnitude, b = -CGFloat.greatestFiniteMagnitude, seen = false
        for i in block.startRow...block.endRow {
            guard let f = frames[i] else { continue }
            t = min(t, f.minY); b = max(b, f.maxY); seen = true
        }
        return seen ? ((t + b) / 2, (t + b) / 2) : nil
    }
}

// MARK: - One aligned diff row

private struct DiffRowView: View {
    let row: DiffRow
    let pane: PaneLayout

    var body: some View {
        if row.kind == .gap {
            gapBar
        } else {
            HStack(alignment: .top, spacing: 0) {
                switch pane {
                case .both:
                    gutter(for: row.left, trailing: true)
                    content(for: row.left, isLeft: true)
                    connectorCell
                    content(for: row.right, isLeft: false)
                    gutter(for: row.right, trailing: false)
                case .leftOnly:
                    gutter(for: row.left, trailing: true)
                    content(for: row.left, isLeft: true)
                case .rightOnly:
                    gutter(for: row.right, trailing: true)
                    content(for: row.right, isLeft: false)
                }
            }
        }
    }

    // MARK: gap separator

    private var gapBar: some View {
        Text(row.gapText ?? "⋯")
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 3)
            .background(Theme.gutter.opacity(0.6))
    }

    // MARK: gutter

    private func gutter(for side: DiffSide, trailing: Bool) -> some View {
        Text(side.lineNumber.map(String.init) ?? "")
            .font(Theme.gutterFont)
            .foregroundStyle(Theme.gutterText)
            .padding(.vertical, Theme.verticalPadding)
            .frame(width: Theme.gutterWidth, alignment: trailing ? .trailing : .leading)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Theme.gutter)
            .padding(trailing ? .trailing : .leading, 4)
    }

    // MARK: content

    private func content(for side: DiffSide, isLeft: Bool) -> some View {
        let tint: Color
        switch side.kind {
        case .equal:   tint = .clear
        case .added:   tint = Theme.addedLine
        case .deleted: tint = Theme.deletedLine
        case .changed: tint = isLeft ? Theme.changedLeftLine : Theme.changedRightLine
        case .empty:   tint = Theme.filler
        }

        return Group {
            if side.kind == .empty {
                Color.clear
            } else {
                styledText(side)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.horizontalPadding)
        .padding(.vertical, Theme.verticalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(tint)
    }

    /// Builds a wrapping `Text` from the word segments, colouring changed runs
    /// with background tints only — no foreground syntax colors.
    private func styledText(_ side: DiffSide) -> Text {
        var attributed = AttributedString()
        for seg in side.segments {
            var piece = AttributedString(seg.text)
            switch seg.kind {
            case .equal:    break
            case .deleted:  piece.backgroundColor = Theme.deletedWord
            case .inserted: piece.backgroundColor = Theme.addedWord
            }
            attributed.append(piece)
        }
        attributed.font = Theme.diffFont
        return Text(attributed)
    }

    // MARK: center column (neutral; the flow ribbons are drawn in the overlay)

    private var connectorCell: some View {
        Color.secondary.opacity(0.05)
            .frame(width: Theme.connectorWidth)
            .frame(maxHeight: .infinity)
    }
}
