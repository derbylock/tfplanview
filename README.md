# tfplanview

A tiny macOS GUI for `terraform plan`: run it in a terraform folder and
it shows the plan as a **resource tree** on the left and a
**side-by-side old → new diff** of the selected resource on the right.

```
tfplanview            # run `terraform plan` in the current folder
```

![Screenshot](./tfplanviewshot.png)

## How it works

Instead of scraping the human-readable plan text, tfplanview asks terraform
for the machine-readable plan (both steps are read-only — *plan only*, no
state or infrastructure changes, and nothing is written into your project):

1. `terraform plan -no-color -out=<temp>` — the plan file goes to a private
   temp folder and is deleted when tfplanview exits.
2. `terraform show -json <temp>` — instant, no provider calls.

(The plan command is configurable — see [Configuration](#configuration) —
and always runs with `-input=false`, so terraform can never block on an
interactive prompt.)

The JSON carries everything the GUI needs:

- `resource_changes[].change.actions` → create / update / replace / destroy
- `before` / `after` → full old and new configs (even unchanged attributes),
  rendered as HCL-style documents and aligned with an LCS line diff
- `after_unknown` → `(known after apply)` markers
- `before_sensitive` / `after_sensitive` → values masked as `(sensitive)`
- `resource_drift` → "changed outside of Terraform" pseudo-resources
- `output_changes` → a merged "Changes to Outputs" node

## GUI

- **Left**: resource tree, grouped by module path, one icon per action
  (green + create, orange ~ update, blue ⇄ replace, red − destroy,
  purple drift, braces for outputs).
- **Right**: two panes, old on the left, new on the right, with word-level
  background highlights, Araxis-style flow ribbons and ↑/↓ hunk navigation.
  Created resources show a single new pane, destroyed ones a single old pane.
- Option buttons: **Changed lines** (on by default) collapses unchanged
  regions into `⋯ N unchanged lines`; turn it off to see the whole resource.
  **Whitespace** demotes whitespace-only pairs to context.
- Drift filters, off by default so the tree shows only actionable changes:
  **Outside TF** reveals resources changed outside Terraform (drift without
  any planned change), **Drifts** reveals the drift comparison nodes of
  resources that are planned to change anyway.
- Live console: while the plan runs, the right pane shows the command's
  output as it happens (also after a failure, and via the terminal button
  in the header).
- Copy a resource's address: the clipboard button in the diff header, or
  right-click a tree row for "Copy Address" / "Copy as --target" — paste
  that into `tfplanview --target '…'` for a targeted run.
- **Apply / Skip banner** with `--apply`: review the plan, then either skip
  or apply the exact analyzed plan file (confirmation dialog, live apply
  output panel, mirrored to the launching terminal).
- Refresh button re-runs the plan; light/dark menu; expand/collapse-all.

## Usage

```
tfplanview [OPTIONS] [EXTRA ARGS…]

  --dir PATH     Run the plan in PATH instead of the current directory.
  --tf PATH      Terraform executable or wrapper script for plan/show/apply
                 (default 'terraform', see configuration below).
  --json FILE    View a previously captured `show -json` output (no exec).
  --select ADDR  Preselect a resource in the tree.
  --target ADDR  Plan *and* apply only these resources (repeatable;
                 terraform -target).
  --apply        Review-gate mode: Apply/Skip banner on top; Apply runs
                 '<base> apply -auto-approve <saved plan>' after a
                 confirmation dialog (see below).
  --dump         Print the parsed tree + first diff to stdout (no GUI).
  -h, --help     Help.

EXTRA ARGS are appended to the plan command, e.g.:
  tfplanview -- -refresh=false -target=module.web
```

Requires terraform ≥ 0.15 (`show -json` of a saved plan). If you use a
wrapper script around terraform, point the command at it (it must forward
all arguments); wrapper chatter printed to stdout before the JSON (token
banners, …) is stripped automatically.

## Configuration

The terraform executable (or wrapper script) is resolved in this order:

1. `--tf '…'` (command line),
2. `tf:` in `~/.config/tfplanview.yaml`,
3. built-in default `terraform`.

Example config (a wrapper script that injects credentials):

```yaml
# ~/.config/tfplanview.yaml
tf: ./tf-wrapper.sh
```

Whichever executable you configure, tfplanview appends the subcommands and
flags itself:

```
<tf> plan -no-color [-target=…] [-input=false] -out=<temp plan file>
<tf> show -json <temp plan file>                                   (parse)
<tf> apply -input=false -auto-approve <plan file>                  (--apply)
```

so the wrapper just needs to forward all arguments. Extra plan flags go
after `--` (e.g. `tfplanview -- -refresh=false`). Only flat `key: value`
lines are read (comments start with `#`); unknown keys are ignored.

## Apply mode (`--apply`)

By default tfplanview is strictly read-only. With `--apply` it keeps the
analyzed plan file (temp dir, removed on exit or after a successful apply)
and adds a banner on top with **Apply** and **Skip**. Apply asks for an
explicit confirmation and then runs

```
<tf> apply -input=false -auto-approve <that exact plan file>
```

so terraform performs precisely the changes you just reviewed — no
re-planning. With `--target ADDR` the plan is scoped to those resources and
the same `-target` flags are passed to the apply (they narrow the saved
plan); the confirmation sheet lists them. Its output streams into a
dedicated live panel (undismissable until the run ends) and is mirrored to
the terminal that launched tfplanview. Skip just continues browsing;
nothing is changed.

## Demo without terraform

The `example/` folder ships a fake wrapper script and a sample plan JSON:

```
cd example
../.build/debug/tfplanview --tf ./tfw.sh           # or the installed binary
../.build/debug/tfplanview --tf ./tfw.sh --apply   # simulated apply
```

## Install

Homebrew (recommended — builds from source, needs Xcode or the Command Line
Tools):

```
brew tap derbylock/tfplanview
brew install tfplanview
```

Or build it yourself:

```
./install.sh                          # release build → ~/.local/bin/tfplanview
```

## Notes

- Plan files contain secrets in clear text; tfplanview stores the temp plan
  under the user's temp directory and removes it on exit. Sensitive
  attributes are additionally masked in the UI via the plan's sensitivity
  tree.
- Unknown planned values appear as `(known after apply)`; attributes whose
  type changed between old and new are shown expanded on both sides.
- Terraform ~1.5's `show -json` can fail on *targeted* plans when the state
  carries legacy attributes (`unsupported attribute "timeouts"`). tfplanview
  then retries the conversion on a throwaway copy of the plan file with those
  attributes removed from the copy's embedded state — so you still see the
  true targeted change set (only the target and its dependencies). As a last
  resort it analyzes a full untargeted plan for viewing. In every case
  `--apply` runs against the original targeted plan file.

## License

MIT — see [LICENSE](LICENSE).
