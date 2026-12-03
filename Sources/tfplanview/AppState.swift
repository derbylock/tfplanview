import Foundation
import Combine

/// Lifecycle of the `--apply` mode's apply run.
enum ApplyState: Equatable {
    case idle
    case running
    case succeeded
    case failed(code: Int32, message: String)
}

/// Owns the plan command invocation and the resulting tree. Refresh-safe.
/// Diff option changes are pure UI re-renders (the plan data doesn't change),
/// so they never re-run terraform.
final class AppState: ObservableObject {
    @Published private(set) var state: LoadState = .loading
    @Published var options = DiffOptions()

    /// Tree filters for drift nodes; both default off so the tree shows only
    /// actionable changes until the user asks for the drift noise.
    /// "Outside TF": drifted resources with no planned change.
    @Published var showDriftOnly = false
    /// "Drifts": #drift comparison nodes attached to resources that change anyway.
    @Published var showDriftOnChanges = false

    /// Live console output of the running plan (stdout + stderr), kept after
    /// the run so failures can be inspected too.
    @Published private(set) var console = ""

    /// Bumped on every successful load so views know the data changed in place.
    @Published private(set) var revision = 0

    // MARK: Apply state (--apply mode)

    @Published private(set) var applyState: ApplyState = .idle
    @Published private(set) var applyLog = ""
    /// True after "Skip" hides the apply banner.
    @Published var applyBannerDismissed = false

    var applyRunning: Bool { if case .running = applyState { return true }; return false }

    /// The exact command an Apply press will run.
    var applyCommandLine: String? {
        guard let p = loaded, let f = p.planFile else { return nil }
        return applyRunLine(planFile: f, quoted: false)
    }

    /// Apply line; `-target` narrows the saved plan to the reviewed subset.
    private func applyRunLine(planFile: String, quoted: Bool) -> String {
        let q = quoted ? PlanRunner.shellQuote : { $0 }
        let targetArgs = config.targets.map { " -target=" + q($0) }.joined()
        return q(config.terraformCmd) + " apply -input=false -auto-approve"
            + targetArgs + " " + q(planFile)
    }

    let config: PlanRunner.Config
    private var generation = 0
    private var applyGeneration = 0

    /// Keep the console bounded (plan runs can be chatty).
    private static let consoleCharCap = 160_000
    private static let consoleTrimTo = 120_000

    init(config: PlanRunner.Config, preloaded: LoadState? = nil) {
        self.config = config
        if let preloaded {
            state = preloaded
            revision = 1
            return
        }
        refresh()
    }

    /// Re-runs the plan in the background and updates `state`.
    func refresh() {
        state = .loading
        console = ""
        applyState = .idle
        applyLog = ""
        applyBannerDismissed = false
        generation += 1
        let g = generation
        let cfg = config
        let oldPlanFile = loaded?.planFile
        let sink: (String) -> Void = { [weak self] chunk in
            DispatchQueue.main.async { self?.appendConsole(chunk, generation: g) }
        }
        Task.detached(priority: .userInitiated) {
            let loadedState = PlanRunner.load(cfg, onOutput: sink)
            await MainActor.run { [weak self] in
                guard let self, self.generation == g else { return }
                // A retained plan file from the previous run is stale now
                // (and contains secrets), so drop it unless it's the same file.
                var newPlanFile: String?
                if case .ready(let p) = loadedState { newPlanFile = p.planFile }
                if let oldPlanFile, oldPlanFile != newPlanFile {
                    try? FileManager.default.removeItem(
                        atPath: (oldPlanFile as NSString).deletingLastPathComponent)
                }
                self.state = loadedState
                self.revision += 1
            }
        }
    }

    private func appendConsole(_ chunk: String, generation g: Int) {
        guard g == generation else { return }   // drop stale runs' late chunks
        console += chunk
        if console.count > Self.consoleCharCap {
            console = "…" + String(console.suffix(Self.consoleTrimTo))
        }
    }

    // MARK: - Applying the saved plan (--apply)

    /// Applies the kept saved plan file — the exact plan that was analyzed.
    /// Output streams into `applyLog` and is mirrored to this process's
    /// stdout, so the launching terminal sees it live too.
    func applyPlan() {
        guard let p = loaded, let planFile = p.planFile, !applyRunning else { return }
        let line = applyRunLine(planFile: planFile, quoted: true)
        applyState = .running
        applyLog = ""
        applyGeneration += 1
        let g = applyGeneration
        let cwd = p.workingDirectory
        print("tfplanview: \(line)")
        Task.detached(priority: .userInitiated) { [weak self] in
            let r = PlanRunner.runShell(line, cwd: cwd) { chunk, _ in
                FileHandle.standardOutput.write(Data(chunk.utf8))    // terminal mirror
                DispatchQueue.main.async { self?.appendApplyLog(chunk, generation: g) }
            }
            DispatchQueue.main.async {
                guard let self, self.applyGeneration == g else { return }
                if r.code == 0 && r.launchError == nil {
                    self.applyState = .succeeded
                    // Applied (and full of secrets): no reason to keep it.
                    try? FileManager.default.removeItem(
                        atPath: (planFile as NSString).deletingLastPathComponent)
                } else {
                    let tail = r.stderr.isEmpty ? r.stdout : r.stderr
                    let message = String(tail.suffix(2000)).trimmingCharacters(in: .whitespacesAndNewlines)
                    self.applyState = .failed(code: r.code, message: message)
                }
            }
        }
    }

    /// After a failure: hide the failure banner, keep browsing.
    func dismissApplyResult() {
        applyState = .idle
        applyBannerDismissed = true
    }

    private func appendApplyLog(_ chunk: String, generation g: Int) {
        guard g == applyGeneration else { return }
        applyLog += chunk
        if applyLog.count > Self.consoleCharCap {
            applyLog = "…" + String(applyLog.suffix(Self.consoleTrimTo))
        }
    }

    /// The loaded plan, if any.
    var loaded: LoadedPlan? {
        if case .ready(let p) = state { return p }
        return nil
    }
}
