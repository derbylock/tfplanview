import SwiftUI
import AppKit

/// Root layout: a resource tree on the left, the side-by-side diff of the
/// selected resource on the right.
struct ContentView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var appearance = AppearanceManager.shared
    @State private var selection: String? = ProcessInfo.processInfo.environment["TFPLANVIEW_SELECT"]
    @State private var outlineProxy: OutlineProxy?
    @State private var showLog = false
    @State private var confirmApply = false
    @State private var showApplyLog = false

    var body: some View {
        VStack(spacing: 0) {
            if state.config.applyMode { applyBanner }
            NavigationSplitView {
                sidebar
                    .navigationSplitViewColumnWidth(min: 240, ideal: 320, max: 520)
            } detail: {
                detail
            }
        }
        .sheet(isPresented: $showLog) { logSheet }
        .sheet(isPresented: $confirmApply) { confirmSheet }
        .sheet(isPresented: $showApplyLog) { applyLogSheet }
        .onChange(of: state.applyState) { newValue in
            if case .running = newValue { showApplyLog = true }   // live output panel
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            header
            controls
            Divider()
            content
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "hammer.fill")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 0) {
                Text(summaryTitle).font(.headline)
                if let plan = state.loaded {
                    Text(plan.summary)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .help(plan.summary + "\n" + plan.commandLine + "\n" + plan.workingDirectory)
                }
            }
            Spacer()
            Button(action: { showLog = true }) {
                Image(systemName: "terminal")
            }
            .help("Show the plan command's output")
            .disabled(state.console.isEmpty && !isBusy)
            Button(action: { state.refresh() }) {
                Image(systemName: "arrow.clockwise")
            }
            .help("Re-run the plan (\(state.config.terraformCmd) plan)")
            .disabled(isBusy)
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    /// Expand/collapse buttons + diff option toggles.
    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Expand") { outlineProxy?.expandAll() }
                Button("Collapse") { outlineProxy?.collapseAll() }
                Spacer()
                // Light/Dark switcher (persisted; "system" follows macOS).
                Menu {
                    ForEach(AppAppearance.allCases, id: \.self) { mode in
                        Button {
                            appearance.mode = mode
                        } label: {
                            if appearance.mode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Label(mode.label, systemImage: mode.symbol)
                            }
                        }
                    }
                } label: {
                    Image(systemName: appearance.mode.symbol)
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Appearance: system / light / dark")
            }
            // Diff/tree options as compact buttons in two columns.
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6),
                                GridItem(.flexible(), spacing: 6)],
                      spacing: 6) {
                Toggle(isOn: $state.options.onlyChangedLines) {
                    Text("Changed lines").frame(maxWidth: .infinity)
                }
                .help("Omit unchanged lines between changes; off shows the whole resource")
                Toggle(isOn: $state.options.ignoreWhitespace) {
                    Text("Whitespace").frame(maxWidth: .infinity)
                }
                .help("Treat whitespace-only edits as equal")
                Toggle(isOn: $state.showDriftOnly) {
                    Text("Outside TF").frame(maxWidth: .infinity)
                }
                .help("Show resources changed outside Terraform (drift without any planned change)")
                Toggle(isOn: $state.showDriftOnChanges) {
                    Text("Drifts").frame(maxWidth: .infinity)
                }
                .help("Show drift comparison nodes for resources that are planned to change anyway")
            }
            .toggleStyle(.button)
            .controlSize(.mini)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var content: some View {
        switch state.state {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("Running \(state.config.terraformCmd) plan…")
                    .font(.callout).foregroundStyle(.secondary)
                Text(state.config.workingDirectory)
                    .font(.caption.monospaced()).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 34)).foregroundStyle(.orange)
                Text("Could not load the plan").font(.headline)
                Text(message)
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16)
                Button("Retry") { state.refresh() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)

        case .ready(let plan):
            if plan.resourcesByID.isEmpty {
                ContentUnavailableCompat(
                    title: "No changes",
                    message: "The plan is empty — infrastructure matches the configuration.",
                    systemImage: "checkmark.seal"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PlanOutline(root: visibleRoot(from: plan), selection: $selection,
                            revision: state.revision,
                            proxy: $outlineProxy)
            }
        }
    }

    // MARK: - Drift visibility filters

    /// Tree filtered by the drift toggles; folders emptied by filtering vanish.
    private func visibleRoot(from plan: LoadedPlan) -> TreeNode {
        TreeNode(id: plan.root.id, name: plan.root.name, isFolder: true, status: plan.root.status,
                 children: (plan.root.children ?? []).compactMap { visibleNode($0, plan: plan) })
    }

    private func visibleNode(_ node: TreeNode, plan: LoadedPlan) -> TreeNode? {
        if !node.isFolder {
            if case .resource(let action) = node.status, action == .drift,
               !isDriftVisible(node.id, plan: plan) { return nil }
            return node
        }
        let kids = (node.children ?? []).compactMap { visibleNode($0, plan: plan) }
        guard !kids.isEmpty else { return nil }
        return TreeNode(id: node.id, name: node.name, isFolder: true, status: node.status, children: kids)
    }

    private func isDriftVisible(_ id: String, plan: LoadedPlan) -> Bool {
        plan.attachedDriftIDs.contains(id) ? state.showDriftOnChanges : state.showDriftOnly
    }

    private var summaryTitle: String {
        switch state.state {
        case .ready(let p): return "\(p.resourcesByID.count) changes"
        case .loading:      return "Planning…"
        case .failed:       return "Error"
        }
    }

    private var isBusy: Bool {
        if case .loading = state.state { return true }
        return state.applyRunning
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        switch state.state {
        case .loading:
            consolePanel(title: "Running \(state.config.terraformCmd) plan…",
                         note: state.config.workingDirectory,
                         error: nil)
        case .failed(let message):
            consolePanel(title: "Could not load the plan", note: nil, error: message)
        case .ready:
            if let plan = state.loaded, let id = selection, let resource = plan.resourcesByID[id] {
                DetailView(resource: resource, options: state.options).id(id)
            } else {
                ContentUnavailableCompat(
                    title: "Select a resource",
                    message: "Pick a resource in the tree to see its old → new diff.",
                    systemImage: "doc.on.doc"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// While the plan runs — and after a failure — the detail area hosts the
    /// live console: status line plus the command's output as it happens.
    private func consolePanel(title: String, note: String?, error: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if error != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                } else {
                    ProgressView().controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout.weight(.medium)).lineLimit(1)
                    if let note {
                        Text(note).font(.caption.monospaced()).foregroundStyle(.tertiary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial)

            if let error {
                Divider()
                Text(error)
                    .font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.red.opacity(0.07))
            }

            Divider()
            ConsoleView(text: state.console)
        }
        .background(Color(NSColor.textBackgroundColor))
    }

    /// Popup with the output of the most recent run (stdout + stderr).
    private var logSheet: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal").foregroundStyle(.secondary)
                Text("Plan output").font(.headline)
                Text(state.loaded?.commandLine ?? "\(state.config.terraformCmd) plan")
                    .font(.caption.monospaced()).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Close") { showLog = false }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
            Divider()
            ConsoleView(text: state.console)
                .frame(minWidth: 720, minHeight: 400)
        }
        .frame(width: 880, height: 580)
    }

    // MARK: - Apply banner & sheets (--apply mode)

    /// Top banner in --apply mode: review the analyzed plan, then Apply or Skip.
    @ViewBuilder
    private var applyBanner: some View {
        if let plan = state.loaded, plan.planFile != nil {
            switch state.applyState {
            case .idle where state.applyBannerDismissed:
                bannerRow(background: Color.secondary.opacity(0.08),
                          symbol: "forward.circle", tint: .secondary,
                          text: "Apply skipped — no changes were made.") {
                    Button("Review apply again") { state.applyBannerDismissed = false }
                }
            case .idle:
                bannerRow(background: Color.secondary.opacity(0.06), symbol: "checklist",
                          tint: .accentColor, text: "Review the plan, then apply it:") {
                    Text(plan.summary).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).help(plan.summary)
                    Button("Skip") { state.applyBannerDismissed = true }
                        .help("Don't apply; keep browsing the diff")
                    Button("Apply…") { confirmApply = true }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .help("Apply this exact saved plan")
                }
            case .running:
                bannerRow(background: Color.blue.opacity(0.10), symbol: "hammer.fill",
                          tint: .blue, text: "Applying the plan — this changes real infrastructure…") {
                    ProgressView().controlSize(.small)
                    Button("Output") { showApplyLog = true }
                }
            case .succeeded:
                bannerRow(background: Color.green.opacity(0.10),
                          symbol: "checkmark.circle.fill", tint: .green,
                          text: "Applied successfully.") {
                    Button("Output") { showApplyLog = true }
                    Button("Re-plan") { state.refresh() }
                }
            case .failed(let code, _):
                bannerRow(background: Color.red.opacity(0.10),
                          symbol: "xmark.octagon.fill", tint: .red,
                          text: "Apply failed (exit code \(code)).") {
                    Button("Output") { showApplyLog = true }
                    Button("Dismiss") { state.dismissApplyResult() }
                }
            }
        }
    }

    private func bannerRow<C: View>(background: Color, symbol: String, tint: Color,
                                    text: String, @ViewBuilder actions: () -> C) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(text).font(.callout)
                Spacer(minLength: 12)
                actions()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(background)
            Divider()
        }
    }

    /// Explicit confirmation before touching real infrastructure.
    private var confirmSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Apply this plan?", systemImage: "exclamationmark.triangle.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.orange)
            Text("This will change real infrastructure. The exact plan analyzed in this window is applied — terraform will not re-plan.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                infoLine("Directory", state.loaded?.workingDirectory ?? "")
                infoLine("Plan", state.loaded?.summary ?? "")
                if !state.config.targets.isEmpty {
                    infoLine("Targets", state.config.targets.joined(separator: "  "))
                }
                infoLine("Command", state.applyCommandLine ?? "")
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Spacer()
                Button("Cancel") { confirmApply = false }.keyboardShortcut(.cancelAction)
                Button("Apply for real") {
                    confirmApply = false
                    state.applyPlan()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 580)
    }

    private func infoLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
                .frame(width: 66, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Live apply console: opens automatically when an apply starts and
    /// cannot be dismissed until the run finishes.
    private var applyLogSheet: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                applyStatusGlyph
                Text("Apply output").font(.headline)
                if case .failed(_, let message) = state.applyState, !message.isEmpty {
                    Text(message)
                        .font(.caption).foregroundStyle(.red)
                        .lineLimit(1).truncationMode(.middle).help(message)
                }
                Spacer()
                if case .succeeded = state.applyState {
                    Button("Re-plan") { state.refresh(); showApplyLog = false }
                }
                Button("Close") { showApplyLog = false }
                    .disabled(state.applyRunning)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(10)
            Divider()
            ConsoleView(text: state.applyLog)
                .frame(minWidth: 720, minHeight: 400)
        }
        .frame(width: 880, height: 580)
        .interactiveDismissDisabled(state.applyRunning)
    }

    @ViewBuilder
    private var applyStatusGlyph: some View {
        switch state.applyState {
        case .idle:     EmptyView()
        case .running:  ProgressView().controlSize(.small)
        case .succeeded: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:   Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        }
    }
}

// MARK: - Console text view

/// Read-only, auto-scrolling console panel for the plan command's output.
struct ConsoleView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.drawsBackground = false
            tv.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            tv.textContainerInset = NSSize(width: 6, height: 8)
            tv.isAutomaticQuoteSubstitutionEnabled = false
            tv.isAutomaticTextReplacementEnabled = false
        }
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let tv = nsView.documentView as? NSTextView else { return }
        if tv.string != text {
            tv.string = text
            tv.scrollToEndOfDocument(nil)   // pin to the newest output
        }
    }
}

// MARK: - Controlled outline (collapsible tree with expand/collapse-all)

/// Thin bridge so SwiftUI buttons can drive the underlying NSOutlineView.
final class OutlineProxy {
    var expandAll: () -> Void = {}
    var collapseAll: () -> Void = {}
}

private struct PlanOutline: NSViewRepresentable {
    let root: TreeNode
    @Binding var selection: String?
    let revision: Int
    @Binding var proxy: OutlineProxy?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = NSOutlineView()
        view.delegate = context.coordinator
        view.dataSource = context.coordinator
        view.headerView = nil
        view.backgroundColor = .clear
        view.indentationPerLevel = 12
        view.rowSizeStyle = .default
        view.autoresizesOutlineColumn = false
        view.style = .sourceList
        view.floatsGroupRows = false
        view.indentationMarkerFollowsCell = true

        // An NSOutlineView renders nothing without at least one column.
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.title = ""
        column.width = 280
        column.minWidth = 120
        column.resizingMask = .autoresizingMask
        view.addTableColumn(column)
        view.outlineTableColumn = column
        view.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle

        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false

        let p = OutlineProxy()
        p.expandAll = { view.expandItem(nil, expandChildren: true) }
        p.collapseAll = {
            view.collapseItem(nil, collapseChildren: true)
            context.coordinator.selectionWasLost = true
        }
        DispatchQueue.main.async { proxy = p }
        context.coordinator.outlineView = view
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let view = nsView.documentView as? NSOutlineView else { return }
        let coordinator = context.coordinator
        if coordinator.lastRevision != revision || coordinator.lastRoot != root {
            // The outline's expansion survives a refresh (addresses stay the
            // same); the very first load opens everything.
            let firstLoad = coordinator.lastRevision == nil
            let live = coordinator.collectExpanded()
            coordinator.nodeByID = Dictionary(uniqueKeysWithValues: flatten(root).map { ($0.id, $0) })
            coordinator.lastRevision = revision
            coordinator.lastRoot = root
            view.reloadData()
            if firstLoad {
                view.expandItem(nil, expandChildren: true)
            } else {
                for id in live where coordinator.nodeByID[id]?.isFolder == true {
                    view.expandItem(coordinator.nodeByID[id])
                }
            }
            coordinator.selectInitial()
        }
    }

    final class Coordinator: NSObject, NSOutlineViewDelegate, NSOutlineViewDataSource {
        var parent: PlanOutline
        weak var outlineView: NSOutlineView?
        var nodeByID: [String: TreeNode] = [:]
        var lastRevision: Int?
        var lastRoot: TreeNode?
        var selectionWasLost = false

        init(_ parent: PlanOutline) { self.parent = parent }

        private var root: TreeNode {
            nodeByID[""] ?? TreeNode(id: "", name: "/", isFolder: true, status: .folder, children: [])
        }

        // DataSource — nil's children are the tree's top-level nodes (no root row).
        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if let node = item as? TreeNode { return node.children?.count ?? 0 }
            return root.children?.count ?? 0
        }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if let node = item as? TreeNode { return node.children![index] }
            return root.children![index]
        }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            (item as? TreeNode)?.isFolder ?? false
        }

        // Delegate
        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? TreeNode else { return nil }
            let id = NSUserInterfaceItemIdentifier("cell")
            let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NodeCell
            let c = cell ?? NodeCell()
            c.identifier = id
            c.configure(with: node)
            return c
        }

        // Snapshot the outline's current expansion (restore it after a reload).
        func collectExpanded() -> Set<String> {
            guard let outlineView else { return [] }
            var ids = Set<String>()
            for row in 0..<outlineView.numberOfRows {
                if let node = outlineView.item(atRow: row) as? TreeNode,
                   node.isFolder, outlineView.isItemExpanded(node) {
                    ids.insert(node.id)
                }
            }
            return ids
        }

        /// Right-click a resource: copy its address (optionally as a
        /// --target argument ready to paste into a terminal).
        func outlineView(_ outlineView: NSOutlineView, menuForItemAt row: Int) -> NSMenu? {
            guard let node = outlineView.item(atRow: row) as? TreeNode, !node.isFolder else { return nil }
            let address = node.id.hasSuffix("#drift")
                ? String(node.id.dropLast("#drift".count))
                : node.id
            let menu = NSMenu()
            menu.addItem(copyItem("Copy Address", address))
            menu.addItem(copyItem("Copy as --target", "--target=\(address)"))
            return menu
        }

        private func copyItem(_ title: String, _ text: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(copyToClipboard(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = text
            return item
        }

        @objc private func copyToClipboard(_ sender: NSMenuItem) {
            guard let text = sender.representedObject as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard let outlineView else { return }
            let row = outlineView.selectedRow
            if row >= 0, let node = outlineView.item(atRow: row) as? TreeNode, !node.isFolder {
                parent.selection = node.id
                selectionWasLost = false
            } else if row < 0, selectionWasLost {
                parent.selection = nil
                selectionWasLost = false
            }
        }

        func selectInitial() {
            guard let outlineView else { return }
            // Prefer the currently-selected id (survives refresh); else first leaf.
            if let id = parent.selection, let node = nodeByID[id], !id.isEmpty {
                var ancestor = outlineView.parent(forItem: node)
                while let a = ancestor {
                    outlineView.expandItem(a)
                    ancestor = outlineView.parent(forItem: a)
                }
                let row = outlineView.row(forItem: node)
                if row >= 0 {
                    outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    return
                }
            }
            if outlineView.selectedRow < 0 {
                if let id = firstLeafID(outlineView: outlineView), let node = nodeByID[id] {
                    let row = outlineView.row(forItem: node)
                    if row >= 0 {
                        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                        // Write outside the view-update cycle: a @State write
                        // issued from within updateNSView is dropped by SwiftUI.
                        DispatchQueue.main.async { self.parent.selection = id }
                        return
                    }
                }
                // Nothing left to show (e.g. filters hid every node).
                DispatchQueue.main.async { self.parent.selection = nil }
            }
        }

        private func firstLeafID(outlineView: NSOutlineView) -> String? {
            for i in 0..<outlineView.numberOfRows {
                if let n = outlineView.item(atRow: i) as? TreeNode, !n.isFolder { return n.id }
            }
            return nodeByID.first(where: { !$0.value.isFolder })?.key
        }
    }
}

/// Flat list of all nodes (for id → node lookup).
private func flatten(_ node: TreeNode) -> [TreeNode] {
    var out = [node]
    for child in node.children ?? [] { out.append(contentsOf: flatten(child)) }
    return out
}

/// Cell that shows the status icon + name for a tree node.
private final class NodeCell: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        addSubview(icon)
        addSubview(label)
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        imageView = icon
        textField = label
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: 12)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(with node: TreeNode) {
        label.stringValue = node.name
        label.toolTip = node.id
        let symbol: String
        let color: NSColor
        switch node.status {
        case .folder:
            symbol = "folder.fill"
            color = NSColor.secondaryLabelColor
        case .resource(let action):
            symbol = action.fileSymbol
            color = NSColor(action.tintColor)
        }
        icon.image = AppImages.symbol(symbol, color: color)
    }
}

/// Renders SF Symbols to NSImage with a tint (works around per-row tinting).
enum AppImages {
    static func symbol(_ name: String, color: NSColor) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            .applying(.init(hierarchicalColor: color))
        return base.withSymbolConfiguration(cfg)
    }
}

/// A small stand-in for `ContentUnavailableView` (which needs macOS 14).
struct ContentUnavailableCompat: View {
    let title: String
    let message: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.title3).foregroundStyle(.secondary)
            Text(message).font(.callout).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(40)
    }
}
