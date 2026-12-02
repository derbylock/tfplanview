import Foundation

/// User settings from `~/.config/tfplanview.yaml`.
///
/// Only flat `key: value` lines are read (comments start with `#`, values may
/// be quoted) — a deliberate subset of YAML, enough for the handful of
/// scalar settings tfplanview has. Unknown keys and unparsable lines are
/// ignored; a missing file simply means "use defaults".
enum ConfigFile {

    static var path: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/tfplanview.yaml").path
    }

    /// The terraform executable / wrapper script configured by the user,
    /// or nil when unset. Reads `tf:` (and the legacy `command:` key, whose
    /// value is reduced to everything before " plan").
    /// Precedence in main: `--tf` > this > built-in default.
    static func base() -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var legacy: String?
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            guard key == "tf" || key == "command" else { continue }

            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            // Drop trailing comments, then surrounding quotes.
            if let hash = value.range(of: " #") {
                value = String(value[..<hash.lowerBound])
            }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t"))
            guard !value.isEmpty else { continue }

            if key == "tf" { return value }
            // Legacy full plan command ("./wrapper plan -no-color") → base.
            if let plan = value.range(of: " plan") { value = String(value[..<plan.lowerBound]) }
            legacy = value
        }
        return legacy
    }
}

