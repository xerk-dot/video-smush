import Foundation

// MARK: - The always-cover list
//
// Strings that are covered in every clip this app touches, without anyone having to
// remember a flag. The things that matter most in a screen recording are usually the
// same few every time - your own name, your own number - and a redaction you have to
// ask for is one you will eventually forget to ask for.
//
// None of it lives in the source, because it is personal data and nobody's name belongs
// in a repository. It comes from two files outside it instead:
//
//   ~/.config/vidsmush/always.txt   one string per line, managed with --always-add
//   .env                            VIDSMUSH_ALWAYS=..., hand-edited, and in .gitignore
//
// The list file is the one the CLI writes to. The env file is for a working copy that
// should carry its own values without ever committing them - the repository ignores it,
// so the strings can sit beside the code they are read by and still never leave the
// machine.

enum Always {
    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/vidsmush/always.txt")

    /// Entries separated by `|` in the env file, because a name has spaces in it and a
    /// phone number has most other punctuation.
    static let envKey = "VIDSMUSH_ALWAYS"
    private static let separator: Character = "|"

    // MARK: Sources

    /// Everything covered on every run, from both sources, in no particular order and
    /// without duplicates.
    static func load() -> [String] {
        var out: [String] = []
        for want in fileItems() + envItems()
        where !out.contains(where: { $0.caseInsensitiveCompare(want) == .orderedSame }) {
            out.append(want)
        }
        return out
    }

    /// The managed list file alone. Everything that writes a list works on this one:
    /// `--always-add` must never fold an env file's values into a file it then rewrites.
    static func fileItems() -> [String] {
        guard let text = try? String(contentsOf: path, encoding: .utf8) else { return [] }
        return entries(in: text.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init))
    }

    /// The env file's `VIDSMUSH_ALWAYS`, or the variable itself when one is exported.
    /// Read out of the file directly rather than put into the environment: `ps -E`
    /// shows a process's environment to its owner, and these are the strings whose
    /// whole purpose is not to be seen.
    static func envItems() -> [String] {
        var raw = ProcessInfo.processInfo.environment[envKey] ?? ""
        if raw.isEmpty, let url = envPath, let values = parseEnv(url)[envKey] { raw = values }
        guard !raw.isEmpty else { return [] }
        return entries(in: raw.split(separator: separator).map(String.init))
    }

    /// The env file being read, if there is one. `VIDSMUSH_ENV` names it outright;
    /// otherwise it is `.env` in the working directory - which is the repository when
    /// the binary is run from it - and then one in the config directory, which is where
    /// an app launched from Finder will find it.
    static var envPath: URL? {
        let fm = FileManager.default
        if let named = ProcessInfo.processInfo.environment["VIDSMUSH_ENV"], !named.isEmpty {
            let url = URL(fileURLWithPath: (named as NSString).expandingTildeInPath)
            return fm.isReadableFile(atPath: url.path) ? url : nil
        }
        let candidates = [
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".env"),
            path.deletingLastPathComponent().appendingPathComponent(".env"),
        ]
        return candidates.first { fm.isReadableFile(atPath: $0.path) }
    }

    /// Where the env entries actually came from - the exported variable when there is
    /// one, because it is read first and a file sitting unused should not be named as
    /// the source of values it did not supply.
    static func envSource() -> String? {
        guard !envItems().isEmpty else { return nil }
        if let exported = ProcessInfo.processInfo.environment[envKey], !exported.isEmpty {
            return "$" + envKey
        }
        return envPath.map(tilde)
    }

    /// Where the entries came from, for a log line that names the sources without ever
    /// naming what is in them.
    static func sources() -> [String] {
        var out: [String] = []
        if !fileItems().isEmpty { out.append(tilde(path)) }
        if let env = envSource() { out.append(env) }
        return out
    }

    // MARK: Parsing

    /// One string per line or per field; `#` starts a comment, blanks are ignored.
    private static func entries(in lines: [String]) -> [String] {
        var out: [String] = []
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            if !out.contains(t) { out.append(t) }
        }
        return out
    }

    /// `KEY=value` lines, `export` and surrounding quotes tolerated. A `#` only starts a
    /// comment at the beginning of a line: trailing ones are not stripped, because a
    /// value is data and may well contain one.
    private static func parseEnv(_ url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            for q in ["\"", "'"] where value.count >= 2 && value.hasPrefix(q) && value.hasSuffix(q) {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty { out[key] = value }
        }
        return out
    }

    private static func tilde(_ url: URL) -> String {
        url.path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }

    // MARK: Editing the list file

    /// Readable by this user and nobody else: the file is a list of exactly the strings
    /// its owner considers too sensitive to leave in a video.
    private static func save(_ items: [String]) -> Bool {
        let dir = path.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let header = """
            # Covered in every video, whether or not --redact is asked for.
            # One string per line. Case is ignored, spacing is flexible, and a run of
            # digits matches however it is punctuated - 415-555-0142 also covers
            # (415) 555-0142 and +1 415.555.0142.
            # Lines starting with # are comments. Delete a line to stop covering it.

            """
        let body = header + items.joined(separator: "\n") + "\n"
        guard (try? body.write(to: path, atomically: true, encoding: .utf8)) != nil else { return false }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return true
    }

    @discardableResult
    static func add(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        var items = fileItems()
        guard !items.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) else { return true }
        items.append(t)
        return save(items)
    }

    @discardableResult
    static func remove(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = fileItems()
        let before = items.count
        items.removeAll { $0.caseInsensitiveCompare(t) == .orderedSame }
        guard items.count != before else { return false }
        return save(items)
    }
}
