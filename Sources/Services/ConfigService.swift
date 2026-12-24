import Foundation

class ConfigService {
    private let configDirectory: URL
    private let configFile: URL
    private let invokingUser: String?

    init() {
        let environment = ProcessInfo.processInfo.environment
        invokingUser = Self.invokingUser(effectiveUserID: geteuid(), environment: environment)

        let appSupport = Self.applicationSupportDirectory(
            effectiveUserID: geteuid(),
            environment: environment,
            fallback: FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first!
        )

        configDirectory = appSupport.appendingPathComponent("MacRunner", isDirectory: true)
        configFile = configDirectory.appendingPathComponent("config.json")

        // Create directory if needed
        try? FileManager.default.createDirectory(
            at: configDirectory,
            withIntermediateDirectories: true
        )
        try? restoreOwnershipIfNeeded()
    }

    func loadConfig() throws -> RunnerConfig {
        guard FileManager.default.fileExists(atPath: configFile.path) else {
            return .default
        }

        let data = try Data(contentsOf: configFile)
        return try JSONDecoder().decode(RunnerConfig.self, from: data)
    }

    /// Last modification time of the config file, used to notice edits made by
    /// another process (e.g. the CLI while the menu bar app is running).
    func modificationDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: configFile.path))?[.modificationDate] as? Date
    }

    func saveConfig(_ config: RunnerConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try data.write(to: configFile, options: .atomic)
        try restoreOwnershipIfNeeded()
    }

    static func invokingUser(effectiveUserID: uid_t, environment: [String: String]) -> String? {
        guard effectiveUserID == 0,
              let sudoUser = environment["SUDO_USER"],
              UserIsolationService.isValidUsername(sudoUser) else {
            return nil
        }
        return sudoUser
    }

    static func applicationSupportDirectory(
        effectiveUserID: uid_t,
        environment: [String: String],
        fallback: URL
    ) -> URL {
        guard let sudoUser = invokingUser(effectiveUserID: effectiveUserID, environment: environment) else {
            return fallback
        }

        return URL(fileURLWithPath: "/Users/\(sudoUser)/Library/Application Support")
    }

    private func restoreOwnershipIfNeeded() throws {
        guard let invokingUser, UserIsolationService.isValidUsername(invokingUser) else { return }

        let skipped = SafeOwnership.restore(at: configDirectory.path, username: invokingUser)
        try Self.requireRestored([configDirectory.path, configFile.path], skipped: skipped)
    }

    /// Unrelated entries may be skipped, but the user must be able to read their own config.
    static func requireRestored(_ paths: [String], skipped: [String]) throws {
        guard let path = paths.first(where: skipped.contains) else { return }
        throw CocoaError(.fileWriteUnknown, userInfo: [
            NSLocalizedDescriptionKey: "Could not restore ownership of '\(path)'. Check it for links or access control lists."
        ])
    }
}

class RunnerDirectory {
    /// Home directory that backs runner storage for a given isolation mode.
    ///
    /// `currentHome` is injectable so teardown code can be tested against a temporary
    /// directory instead of the real home.
    static func homeDirectory(
        isolation: IsolationMode,
        currentHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        usersRoot: URL = URL(fileURLWithPath: "/Users")
    ) -> URL {
        switch isolation {
        case .none, .container:
            return currentHome
        case .dedicatedUser(let username):
            return usersRoot.appendingPathComponent(username, isDirectory: true)
        }
    }

    /// Directory holding every runner workspace for a given isolation mode.
    ///
    /// This is the parent of the per-runner UUID directories, i.e. `~/.mac-runner/runners`.
    static func baseDirectory(
        isolation: IsolationMode = .none,
        currentHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        usersRoot: URL = URL(fileURLWithPath: "/Users")
    ) -> URL {
        homeDirectory(isolation: isolation, currentHome: currentHome, usersRoot: usersRoot)
            .appendingPathComponent(".mac-runner", isDirectory: true)
            .appendingPathComponent("runners", isDirectory: true)
    }

    /// Resolve a runner's workspace path *without* creating it.
    ///
    /// `path(for:isolation:)` creates the directory as a side effect, which makes it
    /// unsuitable for teardown paths that only need to know where a runner lives.
    static func directoryURL(
        for runnerId: UUID,
        isolation: IsolationMode = .none,
        currentHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        usersRoot: URL = URL(fileURLWithPath: "/Users")
    ) -> URL {
        baseDirectory(isolation: isolation, currentHome: currentHome, usersRoot: usersRoot)
            .appendingPathComponent(runnerId.uuidString, isDirectory: true)
    }

    /// Use ~/.mac-runner/runners/ instead of Application Support to avoid
    /// spaces in paths, which break GitHub Actions runner script execution.
    /// When isolation is `.dedicatedUser`, resolve under /Users/{username}/.mac-runner/runners/.
    static func path(for runnerId: UUID, isolation: IsolationMode = .none) throws -> String {
        let runnerDir = directoryURL(for: runnerId, isolation: isolation)

        switch isolation {
        case .none, .container:
            try FileManager.default.createDirectory(
                at: runnerDir,
                withIntermediateDirectories: true
            )
        case .dedicatedUser(let username):
            try Self.createDirectoryWithSudo(at: runnerDir.path, owner: username)
        }

        return runnerDir.path
    }

    /// Delete a runner's workspace directory.
    ///
    /// Workspaces owned by a dedicated service user are not writable by the invoking
    /// user, so those are removed via the same passwordless sudo entry used to create them.
    static func remove(for runnerId: UUID, isolation: IsolationMode = .none) throws {
        let directory = directoryURL(for: runnerId, isolation: isolation)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }

        switch isolation {
        case .none, .container:
            try FileManager.default.removeItem(at: directory)
        case .dedicatedUser:
            try removeDirectoryWithSudo(at: directory.path)
        }
    }

    /// Remove a directory owned by the service user via sudo.
    static func removeDirectoryWithSudo(at path: String) throws {
        // Guard against path traversal or ever handing `rm -rf` a path outside Mac Runner storage.
        let url = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"),
              !path.contains("\0"),
              !url.pathComponents.contains(".."),
              path.contains("/.mac-runner/") || path.hasSuffix("/.mac-runner") else {
            throw RunnerDirectoryError.refusedUnsafeRemoval(path)
        }

        let remove = Process()
        remove.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        remove.environment = ProcessExecutor.minimalSystemEnvironment
        let owner = (try? FileManager.default.attributesOfItem(atPath: path))?[.ownerAccountName] as? String
        if let owner, owner != "root", owner != NSUserName(), UserIsolationService.isValidUsername(owner) {
            // Service-user workspaces are deleted by their owner through the
            // passwordless `sudo -u` shell entry; sudoers doesn't allow root rm.
            let escapedPath = path.replacingOccurrences(of: "'", with: "'\\''")
            remove.arguments = UserIsolationService.sudoShellArguments(
                username: owner,
                shell: "/bin/bash",
                command: "/bin/rm -rf '\(escapedPath)'"
            )
        } else {
            remove.arguments = ["-n", "/bin/rm", "-rf", path]
        }
        remove.standardOutput = FileHandle.nullDevice
        remove.standardError = FileHandle.nullDevice
        try remove.run()
        remove.waitUntilExit()

        guard remove.terminationStatus == 0 else {
            throw RunnerDirectoryError.sudoRemovalFailed(path)
        }
    }

    /// Create a directory as the service user, so it owns the result and root never touches
    /// paths that CI jobs can write to.
    static func createDirectoryWithSudo(at path: String, owner: String) throws {
        let mkdir = Process()
        mkdir.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        mkdir.arguments = try createDirectoryArguments(at: path, owner: owner)
        mkdir.environment = ProcessExecutor.minimalSystemEnvironment
        mkdir.standardOutput = FileHandle.nullDevice
        mkdir.standardError = FileHandle.nullDevice
        try mkdir.run()
        mkdir.waitUntilExit()

        guard mkdir.terminationStatus == 0 else {
            throw RunnerDirectoryError.sudoCreationFailed(path)
        }
    }

    static func createDirectoryArguments(at path: String, owner: String) throws -> [String] {
        guard UserIsolationService.isValidUsername(owner),
              path.hasPrefix("/"),
              !path.contains("\0"),
              !URL(fileURLWithPath: path).pathComponents.contains("..") else {
            throw RunnerDirectoryError.refusedUnsafePath(path)
        }
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return UserIsolationService.sudoShellArguments(
            username: owner,
            shell: "/bin/bash",
            command: "/bin/mkdir -p \(quoted) && [ -w \(quoted) ]"
        )
    }
}

enum RunnerDirectoryError: LocalizedError {
    case refusedUnsafeRemoval(String)
    case sudoRemovalFailed(String)
    case refusedUnsafePath(String)
    case sudoCreationFailed(String)

    var errorDescription: String? {
        switch self {
        case .refusedUnsafeRemoval(let path):
            return "Refusing to remove '\(path)': not a Mac Runner workspace directory."
        case .sudoRemovalFailed(let path):
            return "Failed to remove '\(path)'. Run 'mac-runner setup' to restore sudo access, or delete it manually."
        case .refusedUnsafePath(let path):
            return "Refusing to create '\(path)': not a valid runner directory."
        case .sudoCreationFailed(let path):
            return "Failed to create '\(path)' as the service user. Run 'mac-runner setup' to repair its home directory and sudo access."
        }
    }
}
