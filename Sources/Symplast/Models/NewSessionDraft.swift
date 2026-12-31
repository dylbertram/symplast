import Foundation

/// Screens available in the menu panel.
enum PanelRoute { case list, newSession, settings, remoteBrowser, syncPreview }

/// Editable state for the New/Edit Session form. It lives in `AppStore` (not in
/// the view) so that a folder-picker interaction — which briefly dismisses the
/// menu-bar window — does not lose what you were typing.
struct NewSessionDraft: Codable, Equatable {
    /// What kind of target the other endpoint is.
    enum TargetKind: String, Codable, CaseIterable, Identifiable {
        case remote
        case local
        case custom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .remote: return "Remote (SSH)"
            case .local: return "Local folder"
            case .custom: return "Custom URL"
            }
        }
    }

    /// User-facing sync modes. Mutagen always propagates from the first-listed
    /// endpoint (alpha) to the second (beta) and only offers "local wins"
    /// conflict resolution, so both "remote wins" and one-way direction are
    /// expressed by swapping the endpoint order when the session is created.
    enum ModeChoice: String, Codable, CaseIterable, Identifiable {
        case twoWaySafe
        case twoWayLocalWins
        case twoWayRemoteWins
        case oneWayLocalToRemote
        case oneWayRemoteToLocal

        var id: String { rawValue }

        var title: String {
            switch self {
            case .twoWaySafe: return "Two-way (safe)"
            case .twoWayLocalWins: return "Two-way (local wins)"
            case .twoWayRemoteWins: return "Two-way (remote wins)"
            case .oneWayLocalToRemote: return "One-way (local → remote)"
            case .oneWayRemoteToLocal: return "One-way (remote → local)"
            }
        }

        var isOneWay: Bool { self == .oneWayLocalToRemote || self == .oneWayRemoteToLocal }

        /// Explanation shown under the picker. One-way modes also reflect the
        /// Safe checkbox, so the text clarifies exactly which choice is active.
        func detail(oneWaySafe: Bool, targetIsLocal: Bool = false) -> String {
            Self.naming(detailText(oneWaySafe: oneWaySafe), targetIsLocal: targetIsLocal)
        }

        func title(targetIsLocal: Bool) -> String { Self.naming(title, targetIsLocal: targetIsLocal) }

        /// With a local folder as the target there is no "remote" to speak of.
        private static func naming(_ text: String, targetIsLocal: Bool) -> String {
            guard targetIsLocal else { return text }
            return text.replacingOccurrences(of: "remote", with: "target")
                .replacingOccurrences(of: "Remote", with: "Target")
        }

        private func detailText(oneWaySafe: Bool) -> String {
            switch self {
            case .twoWaySafe:
                return "Changes flow in both directions. If the same file is edited on both sides, it is left as a conflict for you to resolve."
            case .twoWayLocalWins:
                return "Changes flow in both directions, but conflicts are resolved automatically in favour of the local side."
            case .twoWayRemoteWins:
                return "Changes flow in both directions, but conflicts are resolved automatically in favour of the remote side."
            case .oneWayLocalToRemote:
                return oneWaySafe
                    ? "Changes flow only from the local folder to the remote. Remote-only files are left untouched and can become conflicts."
                    : "Replica: the remote is forced to match the local folder exactly. Remote-only files are overwritten or deleted — use with care."
            case .oneWayRemoteToLocal:
                return oneWaySafe
                    ? "Changes flow only from the remote to the local folder. Local-only files are left untouched and can become conflicts."
                    : "Replica: the local folder is forced to match the remote exactly. Local-only files are overwritten or deleted — use with care."
            }
        }

        /// Mutagen only knows the propagation mode; the direction lives in the
        /// endpoint order.
        func mutagenMode(oneWaySafe: Bool) -> String {
            switch self {
            case .twoWaySafe: return "two-way-safe"
            case .twoWayLocalWins, .twoWayRemoteWins: return "two-way-resolved"
            case .oneWayLocalToRemote, .oneWayRemoteToLocal:
                return oneWaySafe ? "one-way-safe" : "one-way-replica"
            }
        }

        /// "Remote wins" and "remote → local" are implemented by listing the
        /// remote endpoint first.
        var swapsEndpoints: Bool { self == .twoWayRemoteWins || self == .oneWayRemoteToLocal }
    }

    var name: String = ""
    var localPath: String = ""
    var targetKind: TargetKind = .remote
    var localTargetPath: String = ""
    var sshUser: String = "admin"
    var sshHost: String = ""
    var sshPort: String = ""
    var sshPath: String = ""
    var customTarget: String = ""
    var modeChoice: ModeChoice = .twoWaySafe
    /// One-way modes run "safe" by default; unchecking turns them into replica.
    var oneWaySafe: Bool = true
    var ignoreText: String = ""
    var ignoreVCS: Bool = true
    var ignoreBuildArtifacts: Bool = false

    /// The directories blocked by Mutagen's `--ignore-vcs` group.
    static let vcsIgnores = [".git/", ".svn/", ".hg/", ".bzr/", "_darcs/", "CVS/"]
    /// Common build output directories/artifacts.
    static let buildIgnores = ["node_modules/", "target/", "build/", "bin/", "*.o"]

    init() {}

    init(from definition: SavedSession) {
        // Sessions can be stored local-first (normal) or remote-first (remote
        // wins), so work out the orientation before filling the fields.
        let alphaIsLocal = Self.looksLocal(definition.alpha)
        let betaIsLocal = Self.looksLocal(definition.beta)
        var local = definition.alpha
        var target = definition.beta
        var remoteFirst = false
        if !alphaIsLocal && betaIsLocal {
            local = definition.beta
            target = definition.alpha
            remoteFirst = true
        }

        name = definition.name
        localPath = local

        if Self.looksLocal(target) {
            targetKind = .local
            localTargetPath = target
        } else if target.hasPrefix("ssh://") || target.contains("@") {
            if parseSSH(target) {
                targetKind = .remote
            } else {
                targetKind = .custom
                customTarget = target
            }
        } else {
            targetKind = .custom
            customTarget = target
        }

        switch definition.mode {
        case "two-way-resolved":
            modeChoice = remoteFirst ? .twoWayRemoteWins : .twoWayLocalWins
        case "one-way-safe", "one-way-replica":
            oneWaySafe = definition.mode == "one-way-safe"
            modeChoice = remoteFirst ? .oneWayRemoteToLocal : .oneWayLocalToRemote
        default:
            modeChoice = .twoWaySafe
        }

        let vcs = Set(Self.vcsIgnores)
        let build = Set(Self.buildIgnores)
        ignoreText = definition.ignorePaths
            .filter { !vcs.contains($0) && !build.contains($0) }
            .joined(separator: "\n")
        ignoreVCS = definition.ignoreVCS || definition.ignorePaths.contains { vcs.contains($0) }
        ignoreBuildArtifacts = definition.ignorePaths.contains { build.contains($0) }
    }

    // MARK: - Derived values

    var customIgnorePaths: [String] {
        ignoreText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Every pattern that will actually be blocked, for display next to the
    /// ignore toggles.
    var effectiveIgnores: [String] {
        var patterns: [String] = []
        if ignoreVCS { patterns += Self.vcsIgnores }
        if ignoreBuildArtifacts { patterns += Self.buildIgnores }
        patterns += customIgnorePaths
        var seen = Set<String>()
        return patterns.filter { seen.insert($0).inserted }
    }

    /// The other endpoint, as a URL.
    var resolvedTarget: String {
        switch targetKind {
        case .local:
            return PathUtil.expand(localTargetPath)
        case .custom:
            return customTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        case .remote:
            let host = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else { return "" }
            return Self.sshURL(user: sshUser.trimmingCharacters(in: .whitespacesAndNewlines), host: host,
                               port: sshPort.trimmingCharacters(in: .whitespacesAndNewlines), path: remotePath)
        }
    }

    /// The remote folder as Mutagen will receive it: absolute, or relative to
    /// the remote home when it starts with `~`.
    var remotePath: String {
        let path = sshPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty || path.hasPrefix("/") || path.hasPrefix("~") ? path : "/" + path
    }

    /// Mutagen has no `ssh://` scheme: it reads that as a host named "ssh". A
    /// port goes between the host and the path instead.
    private static func sshURL(user: String, host: String, port: String, path: String) -> String {
        (user.isEmpty ? "" : "\(user)@") + host + (port.isEmpty ? "" : ":\(port)") + ":" + path
    }

    /// Rewrite the `ssh://` spelling, which the form accepts and older versions
    /// saved, into the one Mutagen understands. Anything else passes through.
    static func mutagenURL(_ value: String) -> String {
        guard value.hasPrefix("ssh://"), let endpoint = parseSSHEndpoint(value) else { return value }
        return sshURL(user: endpoint.user, host: endpoint.host, port: endpoint.port, path: endpoint.path)
    }

    /// True when the chosen mode should list the target endpoint first.
    var swapsEndpoints: Bool {
        guard !resolvedTarget.isEmpty else { return false }
        return modeChoice.swapsEndpoints
    }

    var isValid: Bool { problem == nil }

    /// What still has to be filled in or corrected before the session can be
    /// created, or nil when the form is complete.
    var problem: String? {
        let name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "Enter a session name." }
        // Mutagen's own rule, checked before an edit touches a live session.
        guard name.first?.isLetter == true, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            return "Names use letters, numbers and dashes."
        }
        if PathUtil.expand(localPath).isEmpty { return "Choose a local folder." }
        return targetProblem
    }

    private var targetProblem: String? {
        switch targetKind {
        case .local:
            return resolvedTarget.isEmpty ? "Choose a target folder." : nil
        case .custom:
            if resolvedTarget.isEmpty { return "Enter a target URL." }
            return resolvedTarget.hasPrefix("-") ? "The target can’t start with a dash." : nil
        case .remote:
            let host = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if host.isEmpty { return "Enter the SSH host." }
            // Mutagen would read "a/b:/path" as a local folder, and ssh would
            // read a leading dash as an option.
            if host.contains("/") || resolvedTarget.hasPrefix("-") { return "Check the SSH user and host." }
            let port = sshPort.trimmingCharacters(in: .whitespacesAndNewlines)
            // Mutagen treats a port it can't parse as part of the path.
            if !port.isEmpty && !(Int(port).map { (1...65_535).contains($0) } ?? false) {
                return "Enter a port from 1 to 65535."
            }
            return remotePath.isEmpty ? "Enter the remote folder." : nil
        }
    }

    /// A name Mutagen accepts, suggested from the chosen folder.
    static func suggestedName(forFolder path: String) -> String {
        let words = URL(fileURLWithPath: path).lastPathComponent
            .split { !($0.isLetter || $0.isNumber) }.joined(separator: "-")
        let base = words.first?.isLetter == true ? words : "folder-" + words
        return words.isEmpty ? "folder-sync" : base + "-sync"
    }

    /// Enough filled in to compare the two sides, which needs no session name.
    var canPreview: Bool {
        !PathUtil.expand(localPath).isEmpty && targetProblem == nil
    }

    func toSavedSession() -> SavedSession {
        let local = PathUtil.expand(localPath)
        let target = resolvedTarget

        var ignores = customIgnorePaths
        if ignoreBuildArtifacts { ignores += Self.buildIgnores }
        var seen = Set<String>()
        ignores = ignores.filter { seen.insert($0).inserted }

        return SavedSession(
            name: name.trimmingCharacters(in: .whitespaces),
            alpha: swapsEndpoints ? target : local,
            beta: swapsEndpoints ? local : target,
            mode: modeChoice.mutagenMode(oneWaySafe: oneWaySafe),
            ignorePaths: ignores,
            ignoreVCS: ignoreVCS
        )
    }

    static func looksLocal(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        return trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix(".")
    }

    // MARK: - SSH parsing

    /// Split an SSH-looking target into its components, for both the
    /// `ssh://user@host:port/path` and the `user@host[:port]:path` spelling. Any
    /// other URL scheme, or a bare `host:path` with no user, is not SSH here.
    static func parseSSHEndpoint(_ value: String) -> (user: String, host: String, port: String, path: String)? {
        if value.hasPrefix("ssh://") {
            let rest = String(value.dropFirst("ssh://".count))
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            let authority = String(rest[..<slash])
            var path = String(rest[slash...])
            if path.hasPrefix("/~") { path.removeFirst() }
            guard !authority.isEmpty else { return nil }
            let (user, hostPort) = splitUser(authority)
            let (host, port) = splitPort(hostPort)
            guard let host, !host.isEmpty else { return nil }
            return (user ?? "", host, port ?? "", path)
        }

        // Anything else with a scheme (docker://, http://, …) is a custom
        // Mutagen URL, not an SSH endpoint.
        guard !value.contains("://") else { return nil }
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let prefix = String(value[..<colon])
        guard prefix.contains("@") else { return nil }
        var path = String(value[value.index(after: colon)...])
        let (user, host) = splitUser(prefix)
        guard !host.isEmpty else { return nil }
        var port = ""
        if let end = path.firstIndex(of: ":"), UInt16(path[..<end]) != nil {
            port = String(path[..<end])
            path = String(path[path.index(after: end)...])
        }
        // Mutagen resolves other relative paths against the remote home.
        if !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("~") { path = "~/" + path }
        return (user ?? "", host, port, path)
    }

    private mutating func parseSSH(_ value: String) -> Bool {
        guard let endpoint = Self.parseSSHEndpoint(value) else { return false }
        sshUser = endpoint.user
        sshHost = endpoint.host
        sshPort = endpoint.port
        sshPath = endpoint.path
        return true
    }

    private static func splitUser(_ value: String) -> (String?, String) {
        if let at = value.lastIndex(of: "@") {
            return (String(value[..<at]), String(value[value.index(after: at)...]))
        }
        return (nil, value)
    }

    private static func splitPort(_ value: String) -> (String?, String?) {
        if let colon = value.lastIndex(of: ":") {
            let host = String(value[..<colon])
            let port = String(value[value.index(after: colon)...])
            return (host, port.isEmpty ? nil : port)
        }
        return (value, nil)
    }
}
