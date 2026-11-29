import Foundation

// MARK: - The always-cover list
//
// Strings that are covered in every clip this app touches, without anyone having to
// remember a flag. The things that matter most in a screen recording are usually the
// same few every time - your own name, your own number - and a redaction you have to
// ask for is one you will eventually forget to ask for.
//
// It lives in a file rather than in the source because it is personal data. Nobody's
// name belongs in a repository, and a file in the user's own home can be read, edited
// and emptied without a rebuild.

enum Always {
    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/vidsmush/always.txt")

    /// One string per line; `#` starts a comment, blanks are ignored.
    static func load() -> [String] {
        guard let text = try? String(contentsOf: path, encoding: .utf8) else { return [] }
        var out: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            if !out.contains(t) { out.append(t) }
        }
        return out
    }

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
        var items = load()
        guard !items.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) else { return true }
        items.append(t)
        return save(items)
    }

    @discardableResult
    static func remove(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = load()
        let before = items.count
        items.removeAll { $0.caseInsensitiveCompare(t) == .orderedSame }
        guard items.count != before else { return false }
        return save(items)
    }
}
