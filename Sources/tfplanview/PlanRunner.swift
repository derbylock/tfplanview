import Foundation

// MARK: - Change tree

/// Status shown in the sidebar for a tree node.
enum NodeStatus: Hashable {
    case folder
    case resource(TfAction)
}

/// A node of the resource tree. Folders carry `children`, leaves carry `nil`.
/// `id` identifies a leaf resource in `resourcesByID`.
struct TreeNode: Identifiable, Hashable {
    let id: String
    let name: String
    let isFolder: Bool
    let status: NodeStatus
    let children: [TreeNode]?
}

// MARK: - Loaded plan

/// Everything needed to render a loaded plan.
struct LoadedPlan {
    let root: TreeNode
    let resourcesByID: [String: TfResource]
    let firstResourceID: String?
    let summary: String
    let commandLine: String
    let workingDirectory: String
    let terraformVersion: String?
    /// Saved plan file kept for `--apply` (nil unless apply mode).
    let planFile: String?
    /// Drift nodes for resources that also have a planned change (the rest
    /// are pure "changed outside Terraform" entries).
    let attachedDriftIDs: Set<String>
}

enum LoadState {
    case loading
    case ready(LoadedPlan)
    case failed(String)
}

// MARK: - Running the terraform command and converting to the model

/// Runs
///   <tf> plan -no-color … -out=<tempfile>
///   <tf> show -json <tempfile>
/// in the working directory and turns the JSON into a tree + per-resource map.
/// `<tf>` is the terraform executable or a wrapper script (config file /
/// --tf); all subcommands are appended by tfplanview itself. The plan file
/// is written to a private temp directory and removed afterwards; nothing
/// in the project directory is touched.
enum PlanRunner {

    struct Config {
        /// Terraform executable or wrapper script; `plan`, `show` and
        /// `apply` subcommands are appended automatically.
        var terraformCmd = "terraform"
        var extraArgs: [String] = []
        var workingDirectory: String
        /// Keep the saved plan file after parsing and offer an Apply banner
        /// (--apply); the exact analyzed plan is applied, never a new one.
        var applyMode = false
        /// -target addresses (--target); sent to terraform for both plan
        /// and apply.
        var targets: [String] = []
    }

    // MARK: - Shell plumbing

    struct ShellResult {
        var stdout = ""
        var stderr = ""
        var code: Int32 = -1
        var launchError: String?
    }

    /// Runs `line` through /bin/sh, draining both pipes concurrently (a large
    /// output never deadlocks on a full pipe). `onOutput` receives each chunk
    /// as it arrives — (text, isStderr) — from background queues.
    @discardableResult
    static func runShell(_ line: String, cwd: String,
                         onOutput: ((String, Bool) -> Void)? = nil) -> ShellResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", line]
        proc.currentDirectoryPath = cwd

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let lock = NSLock()
        var outData = Data()
        var errData = Data()
        let drained = DispatchGroup()

        // Readability handlers report data as it arrives; EOF shows up as an
        // empty chunk, which ends that handler's group membership.
        drained.enter()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil
                drained.leave()
            } else {
                lock.lock(); outData.append(chunk); lock.unlock()
                onOutput?(String(data: chunk, encoding: .utf8) ?? "", false)
            }
        }
        drained.enter()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil
                drained.leave()
            } else {
                lock.lock(); errData.append(chunk); lock.unlock()
                onOutput?(String(data: chunk, encoding: .utf8) ?? "", true)
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return ShellResult(launchError: "Could not launch shell: \(error.localizedDescription)")
        }

        proc.waitUntilExit()
        drained.wait()

        return ShellResult(
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? "",
            code: proc.terminationStatus
        )
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Wrapper scripts sometimes print their own chatter to stdout before
    /// terraform runs (token prompts, download banners, …). Keep just the
    /// JSON document: from the first "{" to the last "}".
    static func extractJSON(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") { return trimmed }
        guard let start = raw.firstIndex(of: "{"),
              let end = raw.lastIndex(of: "}") else { return raw }
        return String(raw[start...end])
    }

    // MARK: - Load

    /// Runs plan + `show -json` and parses the result. `onOutput` receives the
    /// plan run's stdout/stderr (and the show run's stderr) as it happens,
    /// from background queues.
    ///
    /// If a *targeted* plan cannot be converted to JSON — terraform ~1.5's
    /// exporter chokes on legacy attributes (like "timeouts") in the state
    /// embedded in targeted plan files — tfplanview retries the conversion on
    /// a throwaway copy of the plan with those attributes removed from the
    /// copy's embedded state. That recovers the true targeted change set: the
    /// changes live in the plan body, which the copy keeps untouched. As a
    /// last resort an untargeted plan is analyzed so the GUI still opens.
    /// Either way `--apply` runs against the *original* targeted plan file.
    static func load(_ cfg: Config, onOutput: ((String) -> Void)? = nil) -> LoadState {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("tfplanview-\(UUID().uuidString)")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let planFile = dir.appendingPathComponent("tfplan").path
        func discardPlan() { try? fm.removeItem(at: dir) }

        var attempt = planAndConvert(cfg, targets: cfg.targets, planFile: planFile, onOutput: onOutput)

        if case .jsonFailed(let detail) = attempt, !cfg.targets.isEmpty {
            // 1. Re-convert the *targeted* plan from a sanitized copy.
            onOutput?("\n--- terraform could not JSON-encode the targeted plan (\(firstLine(detail)))"
                    + "; retrying conversion on a copy with legacy attributes stripped from its state copy ---\n")
            var recovered = false
            if let sanitized = sanitizedPlanCopy(planFile, dir: dir, errorDetail: detail,
                                                 onOutput: onOutput) {
                if case .ok(let model) = showConvert(cfg, planPath: sanitized, onOutput: onOutput) {
                    attempt = .ok(model)
                    recovered = true
                    onOutput?("--- targeted plan recovered; --apply uses the original targeted plan file ---\n")
                } else {
                    onOutput?("--- the sanitized copy did not convert either;"
                            + " falling back to a full untargeted plan for viewing ---\n")
                }
            }
            // 2. Last resort: analyze a full plan so the GUI still opens.
            if !recovered {
                onOutput?("--- running a full plan (view only; apply still uses the targets) ---\n")
                attempt = planAndConvert(cfg, targets: [], planFile: planFile, onOutput: onOutput)
            }
        }

        switch attempt {
        case .planFailed(let state):
            discardPlan()
            return state
        case .jsonFailed(let detail):
            discardPlan()
            var lines = ["Terraform created the plan, but its own `show -json` could not convert it:", detail]
            if detail.contains("marshal") {
                lines.append("""
                    This is terraform's JSON exporter choking on the state embedded in the plan \
                    file — typically legacy attributes (like "timeouts") left by another \
                    provider/terraform version. The plan itself is fine. Workarounds: reconcile \
                    the state with the provider (terraform init -upgrade, or pin the provider the \
                    state was written with), or upgrade terraform.
                    """)
            }
            return .failed(lines.joined(separator: "\n\n"))
        case .ok(let model):
            // In apply mode the analyzed plan file must survive for `apply`.
            if cfg.applyMode {
                return .ready(buildLoaded(model: model, cfg: cfg, planFile: planFile))
            }
            discardPlan()
            return .ready(buildLoaded(model: model, cfg: cfg))
        }
    }

    private static func firstLine(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? "unknown error"
    }

    private enum Attempt {
        case ok(PlanModel)
        case planFailed(LoadState)
        case jsonFailed(String)
    }

    /// One full pipeline run: `<tf> plan -out=…` then `<tf> show -json`.
    private static func planAndConvert(_ cfg: Config, targets: [String], planFile: String,
                                       onOutput: ((String) -> Void)?) -> Attempt {
        let fm = FileManager.default
        let base = shellQuote(cfg.terraformCmd)

        // -no-color keeps the live console clean; -input=false means terraform
        // can never block on an interactive prompt in a GUI.
        let targetArgs = targets.map { " -target=" + shellQuote($0) }.joined()
        let planLine = base + " plan -no-color"
            + " " + cfg.extraArgs.map(shellQuote).joined(separator: " ")
            + targetArgs
            + " -input=false"
            + " -out=" + shellQuote(planFile)
        let planResult = runShell(planLine, cwd: cfg.workingDirectory) { chunk, _ in
            onOutput?(chunk)
        }

        if let launch = planResult.launchError { return .planFailed(.failed(launch)) }
        if planResult.code != 0 || !fm.fileExists(atPath: planFile) {
            var errorLines: [String] = []
            let stderr = planResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stderr.isEmpty { errorLines.append(stderr) }
            errorLines.append("(\(planLine) — exit code \(planResult.code))")
            errorLines.append("Directory: \(cfg.workingDirectory)")
            errorLines.append("Is terraform initialised here (init), and does the wrapper forward arguments?")
            return .planFailed(.failed(errorLines.joined(separator: "\n\n")))
        }

        return showConvert(cfg, planPath: planFile, onOutput: onOutput)
    }

    /// `<tf> show -json <planPath>` + parse into the model.
    private static func showConvert(_ cfg: Config, planPath: String,
                                    onOutput: ((String) -> Void)?) -> Attempt {
        onOutput?("\n--- converting plan to JSON ---\n")
        let showLine = shellQuote(cfg.terraformCmd) + " show -json " + shellQuote(planPath)
        // Only the show command's stderr is streamed: its stdout is the payload.
        let showResult = runShell(showLine, cwd: cfg.workingDirectory) { chunk, isStderr in
            if isStderr { onOutput?(chunk) }
        }
        guard showResult.code == 0, !showResult.stdout.isEmpty else {
            let stderr = showResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            var detail = "Command: \(showLine)\nExit code \(showResult.code)."
            if !stderr.isEmpty { detail += "\n\n" + stderr }
            return .jsonFailed(detail)
        }

        do {
            let model = try PlanJSON.parse(data: Data(extractJSON(showResult.stdout).utf8))
            return .ok(model)
        } catch {
            let head = String(showResult.stdout.prefix(300)).trimmingCharacters(in: .whitespacesAndNewlines)
            return .jsonFailed("\(error)\n\nFirst bytes of `show -json` output:\n\(ValueRenderer.quote(head))")
        }
    }

    /// Names that terraform reports as `unsupported attribute "X"` — the
    /// legacy state keys that break its JSON exporter. "timeouts" is the
    /// usual suspect and is included whenever that error appears.
    static func unsupportedAttributeNames(_ errorDetail: String) -> [String] {
        var names = Set<String>()
        for chunk in errorDetail.components(separatedBy: "unsupported attribute \"") where !chunk.isEmpty {
            if let end = chunk.firstIndex(of: "\"") {
                names.insert(String(chunk[..<end]))
            }
        }
        if errorDetail.contains("unsupported attribute") { names.insert("timeouts") }
        return names.sorted()
    }

    /// Copies the saved plan into the private temp dir and removes every
    /// occurrence of the offending legacy attributes (e.g. "timeouts") from
    /// the copy's embedded state, so `show -json` can marshal it. Plan files
    /// are zip archives (tfplan + tfstate + tfconfig); the plan body with the
    /// actual changes is copied verbatim. The original file is never touched.
    /// Returns nil when no copy could be built.
    private static func sanitizedPlanCopy(_ planFile: String, dir: URL, errorDetail: String,
                                          onOutput: ((String) -> Void)?) -> String? {
        let legacyNames = unsupportedAttributeNames(errorDetail)
        guard !legacyNames.isEmpty else { return nil }

        let fm = FileManager.default
        let work = dir.appendingPathComponent("sanitize")
        // .zip suffix must be explicit: zip silently appends it otherwise,
        // and the resulting path would not be found below.
        let out = dir.appendingPathComponent("tfplan-sanitized.zip").path
        try? fm.removeItem(at: work)
        try? fm.removeItem(atPath: out)

        let unzip = runShell("unzip -qq -o " + shellQuote(planFile) + " -d " + shellQuote(work.path),
                             cwd: dir.path)
        guard unzip.code == 0 else {
            onOutput?("--- could not unpack the plan file: \(firstLine(unzip.stderr)) ---\n")
            return nil
        }

        let stateURL = work.appendingPathComponent("tfstate")
        guard let data = try? Data(contentsOf: stateURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            onOutput?("--- could not read the plan's embedded state JSON ---\n")
            return nil
        }

        var strippedCount = 0
        func strip(_ value: Any) -> Any {
            if let dict = value as? [String: Any] {
                var kept: [String: Any] = [:]
                for (key, child) in dict {
                    if legacyNames.contains(key) { strippedCount += 1 } else { kept[key] = strip(child) }
                }
                return kept
            }
            if let array = value as? [Any] { return array.map(strip) }
            return value
        }

        let stripped = strip(root)
        guard JSONSerialization.isValidJSONObject(stripped),
              let rewritten = try? JSONSerialization.data(withJSONObject: stripped),
              (try? rewritten.write(to: stateURL)) != nil else {
            onOutput?("--- could not rewrite the plan's embedded state JSON ---\n")
            return nil
        }
        onOutput?("--- removed \(strippedCount) legacy attribute(s) [\(legacyNames.joined(separator: ", "))]"
                + " from a copy of the embedded state ---\n")

        let items = ((try? fm.contentsOfDirectory(atPath: work.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .map(shellQuote).joined(separator: " ")
        guard !items.isEmpty else { return nil }
        let zipLine = "zip -q -X -r " + shellQuote(out) + " " + items
        let zip = runShell(zipLine, cwd: work.path)
        if zip.code != 0 || !fm.fileExists(atPath: out) {
            onOutput?("--- could not repack the plan copy (exit \(zip.code): \(firstLine(zip.stderr))) ---\n")
            return nil
        }
        return out
    }

    // MARK: - Tree building

    static func buildLoaded(model: PlanModel, cfg: Config, planFile: String? = nil) -> LoadedPlan {
        let resources = model.allResources
        var byID: [String: TfResource] = [:]
        for r in resources { byID[r.id] = r }

        let plannedAddresses = Set(model.resources.map { $0.address })
        let attachedDrift = Set(model.drift.compactMap { d -> String? in
            guard d.id.hasSuffix("#drift") else { return nil }
            let base = String(d.id.dropLast("#drift".count))
            return plannedAddresses.contains(base) ? d.id : nil
        })

        let root = TreeNode(id: "", name: "", isFolder: true, status: .folder,
                            children: buildTree(resources))
        var cmdLine = cfg.terraformCmd + " plan -no-color " + cfg.extraArgs.joined(separator: " ")
        for t in cfg.targets { cmdLine += " -target=\(t)" }
        return LoadedPlan(root: root,
                          resourcesByID: byID,
                          firstResourceID: resources.first?.id,
                          summary: model.summary,
                          commandLine: cmdLine.trimmingCharacters(in: .whitespaces),
                          workingDirectory: cfg.workingDirectory,
                          terraformVersion: model.terraformVersion,
                          planFile: planFile,
                          attachedDriftIDs: attachedDrift)
    }

    /// Groups addresses into folders: every address component except the last
    /// two becomes a folder; the leaf shows "type.name[index]".
    private static func buildTree(_ resources: [TfResource]) -> [TreeNode] {
        final class PathNode {
            var children: [String: PathNode] = [:]
            var resource: TfResource?
        }
        let rootPath = PathNode()

        for r in resources {
            var node = rootPath
            let comps = addressComponents(r)
            for comp in comps.dropLast() {
                if node.children[comp] == nil { node.children[comp] = PathNode() }
                node = node.children[comp]!
            }
            let leafName = comps.last ?? r.id
            if node.children[leafName] == nil { node.children[leafName] = PathNode() }
            node.children[leafName]!.resource = r
        }

        func convert(_ path: PathNode, _ prefix: String) -> [TreeNode] {
            let sorted = path.children.sorted { lhs, rhs in
                let lf = lhs.value.resource == nil, rf = rhs.value.resource == nil
                if lf != rf { return lf }                    // folders first
                return lhs.key.localizedCaseInsensitiveCompare(rhs.key) == .orderedAscending
            }
            var out: [TreeNode] = []
            for (name, child) in sorted {
                let childID = prefix.isEmpty ? name : prefix + "/" + name
                if let r = child.resource {
                    out.append(TreeNode(id: r.id, name: name, isFolder: false,
                                        status: .resource(r.action), children: nil))
                } else {
                    out.append(TreeNode(id: "dir:" + childID, name: name, isFolder: true,
                                        status: .folder, children: compress(convert(child, childID))))
                }
            }
            return out
        }
        return compress(convert(rootPath, ""))
    }

    /// Bottom-up collapse of single-child folder chains ("module /ig[\"blue\"]").
    private static func compress(_ nodes: [TreeNode]) -> [TreeNode] {
        nodes.map { node in
            guard node.isFolder, var children = node.children else { return node }
            children = compress(children)
            var name = node.name
            while children.count == 1, let only = children.first, only.isFolder {
                name += " /" + only.name
                children = only.children ?? []
            }
            return TreeNode(id: node.id, name: name, isFolder: true, status: node.status, children: children)
        }
    }

    /// Splits "module.ig[\"blue\"].ycp_x.y[\"k\"]" so that dots inside [...]
    /// don't split, and keeps "type.name[index]" as the visible leaf.
    static func addressComponents(_ r: TfResource) -> [String] {
        if r.action == .outputs { return [r.address] }
        var parts: [String] = []
        var depth = 0
        var cur = ""
        for ch in r.address {
            switch ch {
            case "[": depth += 1; cur.append(ch)
            case "]": depth -= 1; cur.append(ch)
            case "." where depth == 0:
                if !cur.isEmpty { parts.append(cur) }
                cur = ""
            default: cur.append(ch)
            }
        }
        if !cur.isEmpty { parts.append(cur) }

        if parts.count >= 2 {
            var leaf = parts.suffix(2).joined(separator: ".")
            if r.action == .drift { leaf += " (drift)" }
            return parts.dropLast(2) + [leaf]
        }
        var leaf = parts.joined(separator: ".")
        if r.action == .drift { leaf += " (drift)" }
        return [leaf.isEmpty ? r.id : leaf]
    }
}
