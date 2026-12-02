import AppKit

// MARK: - Entry point
//
// tfplanview runs a terraform plan in the current directory and shows the
// result as a resource tree with a side-by-side old → new diff.
//
// It invokes (in the working directory):
//
//   <tf> plan -no-color … -out=<temp plan file>
//   <tf> show -json <temp plan file>
//
// <tf> is the terraform executable (default) or a wrapper script that
// forwards all arguments — set it with --tf or `tf:` in
// ~/.config/tfplanview.yaml. The same executable is used for --apply.
//
// The temp plan lives in a private temp folder and is deleted afterwards —
// nothing in your project directory is created or modified.
//
//   tfplanview                        # terraform plan in the current folder
//   tfplanview -- -refresh=false      # extra args forwarded to the plan cmd
//   tfplanview --dir ../prod          # run in another folder
//   tfplanview --tf ./wrapper.sh      # use a wrapper instead of terraform
//   tfplanview --apply                # review gate: Apply/Skip banner, applies
//                                     # the exact analyzed plan file
//   tfplanview --json plan.json       # view a previously saved plan JSON

func printUsage() {
    let usage = """
    tfplanview — a side-by-side terraform plan viewer for macOS

    USAGE:
      tfplanview [OPTIONS] [EXTRA ARGS…]

    Runs `terraform plan` (or the executable given by --tf / the config
    file) in the current folder, converts the saved plan to JSON
    (`show -json`), and shows every planned resource as a tree on the left
    with its old → new diff on the right.

    OPTIONS:
      --dir PATH        Run the plan in PATH instead of the current directory.
      --tf PATH         Terraform executable or wrapper script to use for
                        plan / show / apply. Default: 'terraform',
                        overridable via ~/.config/tfplanview.yaml ('tf: ...').
                        It must forward all arguments; subcommands and flags
                        (-no-color, -input=false, -out, -target) are appended
                        by tfplanview.
      --json FILE       Load a plan JSON file produced by
                        '<tf> show -json <plan>' instead of running terraform.
      --apply           Review-gate mode: keep the analyzed saved plan, show an
                        Apply / Skip banner on top. Apply runs
                        '<tf> apply -input=false -auto-approve <saved plan>'
                        behind a confirmation dialog — it applies exactly the
                        plan you reviewed and mirrors its output to this
                        terminal. The kept plan file lives in the temp folder
                        and is removed on exit or after a successful apply.
      --target ADDR     Plan and apply only these resources (terraform
                        -target semantics). Repeatable. The same targets are
                        passed to the apply command, narrowing the saved plan.
                        Tip: right-click a resource in the tree → "Copy as
                        --target", or use the copy button in the diff header.
      --select ADDRESS  Preselect this resource in the tree (GUI).
      --dump            Print the parsed tree and the diff rows of the first
                        resource to stdout (no GUI). Combine with --json.
      -h, --help        Show this help and exit.

    EXTRA ARGS are appended to the plan command (e.g. -refresh=false).

    NOTES:
      The plan file is written to a temporary directory and removed on exit;
      the project directory is never modified. Sensitive values are shown as
      '(sensitive)', unknown planned values as '(known after apply)'.
    """
    print(usage)
}

let rawArgs = Array(CommandLine.arguments.dropFirst())

var dir = FileManager.default.currentDirectoryPath
var tfCmd: String? = nil            // --tf; resolved against config/defaults below
var jsonFile: String?
var dump = false
var applyMode = false
var targets: [String] = []
var extra: [String] = []

var i = 0
parse: while i < rawArgs.count {
    let arg = rawArgs[i]
    switch arg {
    case "-h", "--help":
        printUsage(); exit(0)
    case "--dir":
        i += 1
        guard i < rawArgs.count else { FileHandle.standardError.write("--dir needs a path\n".data(using: .utf8)!); exit(2) }
        dir = (rawArgs[i] as NSString).expandingTildeInPath
    case "--tf":
        i += 1
        guard i < rawArgs.count else { FileHandle.standardError.write("--tf needs an executable path\n".data(using: .utf8)!); exit(2) }
        tfCmd = rawArgs[i]
    case "--json":
        i += 1
        guard i < rawArgs.count else { FileHandle.standardError.write("--json needs a file\n".data(using: .utf8)!); exit(2) }
        jsonFile = (rawArgs[i] as NSString).expandingTildeInPath
    case "--dump":
        dump = true
    case "--apply":
        applyMode = true
    case "--target":
        i += 1
        guard i < rawArgs.count else { FileHandle.standardError.write("--target needs an address\n".data(using: .utf8)!); exit(2) }
        targets.append(rawArgs[i])
    case "--select":
        i += 1
        guard i < rawArgs.count else { FileHandle.standardError.write("--select needs an address\n".data(using: .utf8)!); exit(2) }
        setenv("TFPLANVIEW_SELECT", rawArgs[i], 1)
    case "--":
        extra.append(contentsOf: rawArgs[(i + 1)...])
        i = rawArgs.count
    default:
        // Accept --flag=value form for tfplanview's own options.
        if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
            let key = String(arg[..<eq])
            let value = String(arg[arg.index(after: eq)...])
            switch key {
            case "--dir":    dir = (value as NSString).expandingTildeInPath; continue parse
            case "--tf":     tfCmd = value; continue parse
            case "--target": targets.append(value); continue parse
            case "--json":   jsonFile = (value as NSString).expandingTildeInPath; continue parse
            case "--select": setenv("TFPLANVIEW_SELECT", value, 1); continue parse
            default: break
            }
        }
        // Unknown double-dash options are typos, not terraform flags
        // (those belong after "--").
        if arg.hasPrefix("--") {
            FileHandle.standardError.write(
                "Unknown option '\(arg)'. Terraform flags go after '--' (see --help).\n".data(using: .utf8)!)
            exit(2)
        }
        extra.append(arg)
    }
    i += 1
}

// Terraform executable precedence: --tf > ~/.config/tfplanview.yaml > default.
let resolvedTf = tfCmd ?? ConfigFile.base() ?? "terraform"
var config = PlanRunner.Config(terraformCmd: resolvedTf, extraArgs: extra, workingDirectory: dir)
config.applyMode = applyMode
config.targets = targets

// Resolve the plan: from a JSON file or by running the command.
var preloaded: LoadState?
if let path = jsonFile {
    guard let data = FileManager.default.contents(atPath: path) else {
        FileHandle.standardError.write("Could not read \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    do {
        // Saved captures may include wrapper chatter too — extract the document.
        let text = String(data: data, encoding: .utf8) ?? ""
        let model = try PlanJSON.parse(data: Data(PlanRunner.extractJSON(text).utf8))
        config.terraformCmd = "(from \(path))"
        config.extraArgs = []
        preloaded = .ready(PlanRunner.buildLoaded(model: model, cfg: config))
    } catch {
        FileHandle.standardError.write("\(error)\n".data(using: .utf8)!)
        exit(1)
    }
} else if dump {
    // Diagnostics must not retain the plan file; that is --apply's job.
    config.applyMode = false
    preloaded = PlanRunner.load(config) { chunk in
        FileHandle.standardError.write(chunk.data(using: .utf8) ?? Data())
    }
}

// Hidden diagnostic: print the parsed tree and the first resource's rows.
if dump {
    switch preloaded ?? .loading {
    case .loading:
        print("loading")
    case .failed(let msg):
        print("FAILED: \(msg)")
    case .ready(let plan):
        print("summary: \(plan.summary)   resources: \(plan.resourcesByID.count)")
        func walk(_ node: TreeNode, _ depth: Int) {
            let pad = String(repeating: "  ", count: depth)
            if case .resource(let a) = node.status {
                print("\(pad)- \(node.name)  [\(a.shortLabel)]  id=\(node.id)")
            } else {
                print("\(pad)[dir] \(node.name)")
            }
            for c in node.children ?? [] { walk(c, depth + 1) }
        }
        for top in plan.root.children ?? [] { walk(top, 0) }

        if let id = plan.firstResourceID, let r = plan.resourcesByID[id] {
            let doc = ValueRenderer.render(resource: r)
            let built = DocDiff.build(old: doc.oldLines, new: doc.newLines, options: DiffOptions())
            print("--- rows for \(r.address) ---")
            for (n, row) in built.rows.enumerated() {
                let l = row.left.lineNumber.map(String.init) ?? "  "
                let rn = row.right.lineNumber.map(String.init) ?? "  "
                print("\(n) \(row.kind) | \(l): \(row.left.text) || \(rn): \(row.right.text)")
            }
            print("changed=\(built.changedCount) added=\(built.addedCount) removed=\(built.removedCount) blocks=\(built.changeBlocks.count)")
        }
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate(config: config, preloaded: preloaded)
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
