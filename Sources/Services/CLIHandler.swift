import Foundation

enum CLIHandler {
    /// Process exit status for the command that ran; commands set it on failure.
    @MainActor static var exitCode: Int32 = 0

    static var version: String {
        version(executablePath: CommandLine.arguments.first)
    }

    static func version(executablePath: String?, mainBundle: Bundle = .main) -> String {
        if let bundledVersion = bundleVersion(from: mainBundle) {
            return bundledVersion
        }

        guard let executablePath else {
            return "dev"
        }

        let resolvedPath: String
        if !executablePath.contains("/"),
           let pathResolved = resolveFromPATH(executablePath) {
            resolvedPath = pathResolved
        } else {
            resolvedPath = executablePath
        }

        let executableURL = URL(fileURLWithPath: resolvedPath).resolvingSymlinksInPath()

        if let appBundleURL = enclosingAppBundleURL(for: executableURL),
           let appBundle = Bundle(url: appBundleURL),
           let bundledVersion = bundleVersion(from: appBundle) {
            return bundledVersion
        }

        return "dev"
    }

    private static func resolveFromPATH(_ name: String) -> String? {
        guard let pathEnv = ProcessInfo.processInfo.environment["PATH"] else { return nil }
        for dir in pathEnv.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.fileExists(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func bundleVersion(from bundle: Bundle) -> String? {
        bundle.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    static func enclosingAppBundleURL(for executableURL: URL) -> URL? {
        var currentURL = executableURL.deletingLastPathComponent()

        while currentURL.path != "/" {
            if currentURL.pathExtension == "app" {
                return currentURL
            }

            let parentURL = currentURL.deletingLastPathComponent()
            if parentURL == currentURL {
                break
            }

            currentURL = parentURL
        }

        return nil
    }

    @MainActor
    static func handle(arguments: [String]) async -> Bool {
        // arguments[0] is the binary path; real args start at [1]
        let args = Array(arguments.dropFirst())

        guard let command = args.first else {
            return false // no CLI args → launch GUI
        }

        switch command {
        case "help", "--help", "-h":
            printUsage()
        case "version", "--version", "-v":
            print("mac-runner \(version)")
        case "auth":
            await handleAuth()
        case "list":
            await handleList()
        case "add":
            await handleAdd(args: Array(args.dropFirst()))
        case "remove":
            await handleRemove(args: Array(args.dropFirst()))
        case "start":
            await handleStart(args: Array(args.dropFirst()))
        case "stop":
            await handleStop(args: Array(args.dropFirst()))
        case "status":
            await handleStatus(args: Array(args.dropFirst()))
        case "setup":
            await handleSetup(args: Array(args.dropFirst()))
        case "uninstall":
            await handleUninstall(args: Array(args.dropFirst()))
        case "cleanup":
            await handleCleanup(args: Array(args.dropFirst()))
        case "apply":
            await handleApply(args: Array(args.dropFirst()))
        case "export":
            await handleExport(args: Array(args.dropFirst()))
        case "logs":
            await handleLogs(args: Array(args.dropFirst()))
        case "schedule":
            await handleSchedule(args: Array(args.dropFirst()))
        case "battery":
            await handleBattery(args: Array(args.dropFirst()))
        case "vm":
            await handleVM(args: Array(args.dropFirst()))
        case "attest":
            await handleAttest(args: Array(args.dropFirst()))
        case "security-check":
            await handleSecurityCheck(args: Array(args.dropFirst()))
        case "sandbox-profile":
            await handleSandboxProfile(args: Array(args.dropFirst()))
        case "install-daemon":
            await handleInstallDaemon(args: Array(args.dropFirst()))
        case "probe":
            await handleProbe(args: Array(args.dropFirst()))
        case "sidecar":
            await handleSidecar(args: Array(args.dropFirst()))
        case "worker":
            await handleWorker(args: Array(args.dropFirst()))
        default:
            print("Unknown command: \(command)")
            printUsage()
        }

        return true // handled as CLI
    }

    // MARK: - Commands

    private static func printUsage() {
        print("""
        mac-runner - GitHub Actions self-hosted runner manager

        USAGE:
          mac-runner                     Launch GUI (menu bar app)
          mac-runner <command> [options]  Run CLI command

        COMMANDS:
          auth              Show GitHub authentication status
          list              List configured runners
          add <target>      Add a new runner (repo by default; pass --org for org-level)
          remove <name>     Remove a runner
          start <name>      Start a runner
          stop <name>       Stop a runner
          status            Show runner status summary (--resources for CPU/memory/disk)
          setup             Set up dedicated user isolation
          cleanup           Remove idle runner workspaces and CI caches
          apply             Create/update/remove runners to match a config file
          export            Write the current runners as a config file
          logs <name>       Show a runner's logs (--follow to stream, --diag for diagnostics)
          schedule          Show or set quiet hours (daily pause window)
          battery           Show or set pausing on low battery
          vm <subcommand>   Manage isolated ephemeral macOS VMs (list|create|start|stop|destroy|status)
          attest            Generate a signed Apple Silicon hardware attestation (--challenge, --tier, --json)
          security-check    Audit host SIP/SSV/Boot/Hardened-Runtime/MDM Tier 2 readiness (--tier, --json)
          sandbox-profile   Generate strict macOS Seatbelt (.sb) containment profile for VM workers
          install-daemon    Generate _dittocompute unprivileged LaunchDaemon plist, profile & setup script
          probe             Inspect Apple Silicon capabilities & run micro-benchmarks (--json)
          sidecar           Run loopback-only (127.0.0.1) authenticated JSON daemon for Ditto Desktop
          worker            Run live Ditto Mac Compute polling daemon with authenticated egress relay
          uninstall         Remove all runners and every file Mac Runner created
          help              Show this help message
          version           Show version

        ADD OPTIONS:
          --org                Register an organization-level runner (target is the org login)
          --repo               Register a repository-level runner (default)
          --name <name>        Runner name (default: auto-generated)
          --labels <l1,l2>     Comma-separated labels (default: macos)
          --isolation <mode>   Isolation mode: none|user|container (default: global)
          --enable-gui         Enable GUI access (default: headless)
          --image <ref>        Container image for --isolation container (default: ghcr.io/actions/actions-runner:latest)

        SETUP OPTIONS:
          --teardown        Remove isolation (delete user, sudoers, reset config)

        APPLY OPTIONS:
          -f, --file <path>           Config file (default ./.mac-runner.yml, then ~/.mac-runner/config.yml)
          --dry-run                   Show the plan without changing anything
          --yes, -y                   Don't ask before removing or re-registering runners
          --no-prune                  Keep runners that aren't in the file

        EXPORT OPTIONS:
          -o, --output <path>         Write to a file instead of stdout

        LOGS OPTIONS:
          -n, --lines <N>             Show the last N lines (default 50)
          -f, --follow                Keep printing new lines (Ctrl-C to stop)
          --diag                      Show the runner's diagnostics log (_diag/Runner_*)
          --job                       Show the newest job's diagnostics log (_diag/Worker_*)

        SCHEDULE OPTIONS:
          --start HH:mm --end HH:mm   Pause runners daily in this window (may cross midnight)
          --off                       Turn global quiet hours off
          --runner <name>             Apply to one runner; also accepts --never or --global

        BATTERY OPTIONS:
          on|off                      Pause runners when on battery below the threshold
          --threshold <percent>       Battery threshold (5-95, default 20)

        CLEANUP OPTIONS:
          --dry-run         Show what would be removed
          --workspaces-only Keep shared language, Homebrew, and Xcode caches

        UNINSTALL OPTIONS:
          --dry-run         Show what would be removed without deleting anything
          --yes, -y         Skip the confirmation prompt
          --include-app     Also delete MacRunner.app and the mac-runner symlink
          --keep-runners    Leave runners registered on GitHub (delete local files only)

        EXAMPLES:
          mac-runner auth
          mac-runner add owner/repo --name my-runner --labels macos,arm64
          mac-runner add my-org --org --labels macos,arm64
          mac-runner add owner/repo --isolation container
          mac-runner add owner/repo --isolation container --image ghcr.io/myorg/runner:latest
          mac-runner add owner/repo --isolation user
          mac-runner add owner/repo --enable-gui
          mac-runner list
          mac-runner start my-runner
          mac-runner stop my-runner
          mac-runner remove my-runner
          sudo mac-runner setup
          sudo mac-runner setup --teardown
          mac-runner cleanup --dry-run
          mac-runner export -o .mac-runner.yml
          mac-runner apply --dry-run
          mac-runner logs my-runner --follow
          mac-runner status --resources
          mac-runner schedule --start 22:00 --end 06:00
          mac-runner battery on --threshold 25
        """)
    }

    @MainActor
    private static func handleAuth() async {
        let status = await GHCLIService.shared.authStatus()
        print(status)
    }

    @MainActor
    private static func handleList() async {
        let manager = RunnerManager()
        let runners = manager.runners

        if runners.isEmpty {
            print("No runners configured.")
            return
        }

        let globalMode = manager.currentSettings.isolationMode

        // Pre-compute isolation text for column sizing
        let isolationTexts = runners.map { runner -> String in
            let effective = runner.effectiveIsolationMode(global: globalMode)
            let isInherited = runner.isolationMode == nil
            return "\(effective.icon) \(effective.displayName)\(isInherited ? " (global)" : "")"
        }

        // Display the scope alongside the identifier so org-level runners are
        // visually distinguishable from repo-level runners with similar names.
        let targets = runners.map { runner -> String in
            runner.scope == .org ? "\(runner.repo) (org)" : runner.repo
        }

        // Table header
        let nameW = max(runners.map(\.name.count).max() ?? 4, 4)
        let repoW = max(targets.map(\.count).max() ?? 4, 6)
        let isoW = max(isolationTexts.map(\.count).max() ?? 9, 9)

        let header = "  \("NAME".padding(toLength: nameW, withPad: " ", startingAt: 0))  \("TARGET".padding(toLength: repoW, withPad: " ", startingAt: 0))  STATUS      \("ISOLATION".padding(toLength: isoW, withPad: " ", startingAt: 0))  GUI       LABELS"
        print(header)

        for ((runner, isolationText), target) in zip(zip(runners, isolationTexts), targets) {
            let status = "\(runner.status.icon) \(runner.status.rawValue)"
            let labels = runner.labels.joined(separator: ",")
            let guiStatus = runner.enableGUI ? "enabled " : "headless"
            let line = "  \(runner.name.padding(toLength: nameW, withPad: " ", startingAt: 0))  \(target.padding(toLength: repoW, withPad: " ", startingAt: 0))  \(status.padding(toLength: 10, withPad: " ", startingAt: 0))  \(isolationText.padding(toLength: isoW, withPad: " ", startingAt: 0))  \(guiStatus)  \(labels)"
            print(line)
        }
    }

    @MainActor
    private static func handleAdd(args: [String]) async {
        guard let target = args.first else {
            print("Error: repository or organization required")
            print("Usage: mac-runner add <owner/repo> [--name <name>] [--labels <l1,l2>] [--isolation <mode>] [--enable-gui] [--open-files <limit>]")
            print("       mac-runner add <org> --org [--name <name>] [--labels <l1,l2>] [--isolation <mode>] [--enable-gui] [--open-files <limit>]")
            return
        }

        var name = "mac-runner-\(ProcessInfo.processInfo.hostName.prefix(8))-\(Int.random(in: 1000...9999))"
        var labels: [String]?
        var isolationMode: IsolationMode? = nil
        var enableGUI = false
        var openFileLimit: Int? = nil
        var scope: RunnerScope = .repo
        var image: String?

        // Parse optional flags
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--org":
                scope = .org
                i += 1
            case "--repo":
                scope = .repo
                i += 1
            case "--name" where i + 1 < args.count:
                name = args[i + 1]
                i += 2
            case "--labels" where i + 1 < args.count:
                labels = args[i + 1].split(separator: ",").map(String.init)
                i += 2
            case "--isolation" where i + 1 < args.count:
                let mode = args[i + 1].lowercased()
                switch mode {
                case "none":
                    isolationMode = IsolationMode.none  // not `.none`, which would be Optional.none (use global)
                case "user":
                    isolationMode = .dedicatedUser(username: IsolationMode.defaultUsername)
                case "container":
                    isolationMode = .container
                default:
                    print("Error: invalid isolation mode '\(mode)'. Valid options: none, user, container")
                    return
                }
                i += 2
            case "--enable-gui":
                enableGUI = true
                i += 1
            case "--image" where i + 1 < args.count:
                image = args[i + 1]
                i += 2
            case "--open-files" where i + 1 < args.count:
                guard let parsed = Int(args[i + 1]), parsed > 0 else {
                    print("Error: --open-files must be a positive integer")
                    return
                }
                openFileLimit = parsed
                i += 2
            default:
                i += 1
            }
        }

        // Validate the identifier shape against the chosen scope.
        switch scope {
        case .repo:
            guard target.contains("/") else {
                print("Error: repository required in owner/repo format (or pass --org to register an organization runner)")
                return
            }
        case .org:
            guard !target.contains("/") else {
                print("Error: --org expects an organization login only (no slashes)")
                return
            }
        }

        // Check auth first
        let authState = await GHCLIService.shared.validateAuth()
        guard authState.isAuthenticated else {
            print("Error: \(authState.recoveryMessage)")
            return
        }

        let manager = RunnerManager()
        let effectiveIsolation = isolationMode ?? manager.currentSettings.isolationMode
        if image != nil && effectiveIsolation != .container {
            print("Error: --image only applies to container isolation (--isolation container)")
            return
        }

        let scopeLabel = scope == .org ? "\(target) (org)" : target
        print("Adding runner '\(name)' for \(scopeLabel)...")
        do {
            try await manager.addRunner(
                name: name,
                repo: target,
                scope: scope,
                labels: labels ?? Runner.defaultLabels(for: effectiveIsolation),
                isolationMode: isolationMode,
                enableGUI: enableGUI,
                openFileLimit: openFileLimit,
                containerImage: image
            )
            var message = "Runner '\(name)' added"
            if let mode = isolationMode {
                message += " with \(mode.displayName) isolation"
            } else {
                message += " (using global isolation mode)"
            }
            message += enableGUI ? " with GUI access" : " (headless)"
            if let openFileLimit {
                message += " and open file limit \(openFileLimit)"
            }
            message += " and started successfully!"
            print(message)
            await hostContainerRunnersInForeground(manager: manager)
        } catch {
            print("Error: \(error.localizedDescription)")
        }
    }

    /// A container runner's Linux VM lives inside the process that started it,
    /// so a CLI that started any stays in the foreground, streaming their output,
    /// until Ctrl-C stops them. It also stays up through crash auto-restarts.
    @MainActor
    static func hostContainerRunnersInForeground(manager: RunnerManager) async {
        let hosted = manager.hostedContainerRunnerIDs
        guard !hosted.isEmpty else { return }
        let names = hosted.compactMap { id in manager.runners.first { $0.id == id }?.name }.sorted()
        print("Container runners run inside this process (\(names.joined(separator: ", "))). Leave it open; press Ctrl-C to stop them.")
        print("(Start them from the Mac Runner menu bar app to keep them running in the background.)")

        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        var stopRequested = false
        interrupt.setEventHandler { stopRequested = true }
        interrupt.resume()
        defer {
            interrupt.cancel()
            signal(SIGINT, SIG_DFL)
        }

        var followers: [UUID: LogFollower] = [:]
        for id in hosted {
            if let runner = manager.runners.first(where: { $0.id == id }),
               let path = manager.logPath(for: runner, source: .output) {
                // Only new output: earlier runs' lines are already in the log.
                followers[id] = LogFollower(path: path, startAtEnd: true)
            }
        }
        func isAlive(_ id: UUID) -> Bool {
            manager.runners.first(where: { $0.id == id })?.status == .running || manager.hasPendingRestart(id)
        }

        while hosted.contains(where: isAlive) {
            if stopRequested {
                for id in hosted where isAlive(id) {
                    let name = manager.runners.first { $0.id == id }?.name ?? id.uuidString
                    print("\nStopping '\(name)'...")
                    try? await manager.stopRunner(id)
                }
                break
            }
            for id in hosted {
                let prefix = hosted.count > 1 ? "[\(manager.runners.first { $0.id == id }?.name ?? "")] " : ""
                for line in followers[id]?.readNewLines() ?? [] {
                    print(prefix + line)
                }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        print(names.count == 1 ? "Runner '\(names[0])' stopped." : "Runners stopped: \(names.joined(separator: ", ")).")
    }

    @MainActor
    private static func handleRemove(args: [String]) async {
        guard let name = args.first else {
            print("Error: runner name required")
            print("Usage: mac-runner remove <name>")
            return
        }

        let manager = RunnerManager()
        guard let runner = manager.runner(named: name) else {
            print("Error: runner '\(name)' not found")
            return
        }

        print("Removing runner '\(name)'...")
        do {
            try await manager.removeRunner(runner.id)
            print("Runner '\(name)' removed.")
        } catch {
            print("Error: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func handleStart(args: [String]) async {
        guard let name = args.first else {
            print("Error: runner name required")
            print("Usage: mac-runner start <name>")
            return
        }

        let manager = RunnerManager()
        guard let runner = manager.runner(named: name) else {
            print("Error: runner '\(name)' not found")
            return
        }

        print("Starting runner '\(name)'...")
        do {
            try await manager.startRunner(runner.id)
            print("Runner '\(name)' started.")
            await hostContainerRunnersInForeground(manager: manager)
        } catch {
            print("Error: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func handleStop(args: [String]) async {
        guard let name = args.first else {
            print("Error: runner name required")
            print("Usage: mac-runner stop <name>")
            return
        }

        let manager = RunnerManager()
        guard let runner = manager.runner(named: name) else {
            print("Error: runner '\(name)' not found")
            return
        }

        print("Stopping runner '\(name)'...")
        do {
            try await manager.stopRunner(runner.id)
            print("Runner '\(name)' stopped.")
        } catch {
            print("Error: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func handleStatus(args: [String]) async {
        let manager = RunnerManager()
        let runners = manager.runners

        if args.contains("--resources") {
            await manager.refreshResourceUsage(measureDisk: true)
            print(resourceTable(runners: runners, usage: manager.resourceUsage))
            return
        }

        let running = runners.filter { $0.status == .running }.count
        let stopped = runners.filter { $0.status == .stopped }.count
        let paused = runners.filter { $0.status == .paused }.count
        let errored = runners.filter { $0.status == .error }.count

        print("mac-runner Status")
        print("  Total runners: \(runners.count)")
        print("  Running: \(running)")
        print("  Stopped: \(stopped)")
        if paused > 0 { print("  Paused: \(paused)") }
        if errored > 0 { print("  Errors: \(errored)") }

        let authenticated = await GHCLIService.shared.checkAuth()
        print("  GitHub auth: \(authenticated ? "authenticated" : "not authenticated")")

        for line in autoPauseStatusLines(manager: manager) {
            print("  \(line)")
        }

        switch manager.currentSettings.isolationMode {
        case .none:
            print("  Global isolation: disabled")
        case .dedicatedUser(let username):
            print("  Global isolation: user (\(username))")
        case .container:
            print("  Global isolation: container")
        }
    }

    /// `mac-runner status --resources` output.
    static func resourceTable(runners: [Runner], usage: [UUID: RunnerResourceUsage]) -> String {
        let running = runners.filter { $0.status == .running || usage[$0.id] != nil }.sorted { $0.name < $1.name }
        guard !running.isEmpty else { return "No running runners." }

        var rows = [["NAME", "CPU", "MEMORY", "DISK", "PROCS"]]
        for runner in running {
            guard let item = usage[runner.id] else {
                // e.g. a container runner whose VM lives in another Mac Runner process.
                rows.append([runner.name, "-", "-", "-", "-"])
                continue
            }
            rows.append([runner.name, item.cpuText, item.memoryText, item.diskText ?? "-", "\(item.processCount)"])
        }
        let total = RunnerResourceUsage.total(running.compactMap { usage[$0.id] })
        rows.append(["TOTAL", total.cpuText, total.memoryText, total.diskText ?? "-", "\(total.processCount)"])

        let widths = (0..<rows[0].count).map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            row.enumerated().map { column, value in
                column == 0 ? value.padding(toLength: widths[column], withPad: " ", startingAt: 0)
                    : String(repeating: " ", count: widths[column] - value.count) + value
            }.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    @MainActor
    static func autoPauseStatusLines(manager: RunnerManager, now: Date = Date()) -> [String] {
        let settings = manager.currentSettings
        var lines: [String] = []

        if let quietHours = settings.quietHours, quietHours.enabled {
            let state = quietHours.isActive(at: now) ? "active now" : "inactive"
            lines.append("Quiet hours: \(quietHours.displayRange) (\(state))")
        } else {
            lines.append("Quiet hours: off")
        }

        if settings.pauseOnBattery {
            lines.append("Low-battery pause: below \(settings.batteryPauseThreshold)%")
        } else {
            lines.append("Low-battery pause: off")
        }

        for runner in manager.runners.sorted(by: { $0.name < $1.name }) {
            if let quietHours = runner.quietHours {
                lines.append("  \(runner.name): \(quietHours.enabled ? "quiet hours \(quietHours.displayRange)" : "never pauses for quiet hours")")
            }
            if runner.status == .paused, let reason = runner.autoPauseReason {
                lines.append("  \(runner.name): paused for \(reason.displayName)")
            }
        }
        return lines
    }

    @MainActor
    private static func handleApply(args: [String]) async {
        var path: String?
        var dryRun = false
        var assumeYes = false
        var prune = true
        var i = 0
        while i < args.count {
            switch args[i] {
            case "-f", "--file":
                guard i + 1 < args.count else {
                    print("Error: \(args[i]) requires a path")
                    exitCode = 1
                    return
                }
                path = args[i + 1]
                i += 2
            case "--dry-run": dryRun = true; i += 1
            case "--yes", "-y": assumeYes = true; i += 1
            case "--no-prune": prune = false; i += 1
            default:
                print("Error: unknown option '\(args[i])'")
                exitCode = 1
                return
            }
        }

        let file = path ?? DeclarativeConfig.defaultPath()
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
            print("Error: can't read \(file). Create one with: mac-runner export -o .mac-runner.yml")
            exitCode = 1
            return
        }

        let manager = RunnerManager()
        let desired: [DesiredRunner]
        let desiredSettings: AppSettings
        do {
            let config = try DeclarativeConfig.parse(text)
            desiredSettings = try config.resolvedSettings(manager.currentSettings)
            desired = try config.desiredRunners(globalIsolation: desiredSettings.isolationMode)
        } catch {
            print("Error: \(error.localizedDescription)")
            exitCode = 1
            return
        }

        let changes = ConfigPlanner.plan(
            desired: desired,
            desiredSettings: desiredSettings,
            current: manager.runners,
            currentSettings: manager.currentSettings,
            prune: prune
        )
        print("Plan for \(file):")
        guard !changes.isEmpty else {
            print("  No changes; runners already match.")
            return
        }
        for change in changes {
            print("  \(change.summary)")
        }
        guard !dryRun else { return }

        if changes.contains(where: \.isDestructive) && !assumeYes {
            print("\nThis removes or re-registers runners. Continue? [y/N] ", terminator: "")
            guard readLine()?.lowercased().hasPrefix("y") == true else {
                print("Cancelled.")
                exitCode = 1
                return
            }
        }

        let failures = await manager.apply(changes, settings: desiredSettings) { change, outcome in
            switch outcome {
            case .applied(let note):
                print("✓ \(change.summary)\(note.map { " — \($0)" } ?? "")")
            case .failed(let error):
                print("✗ \(change.summary): \(error.localizedDescription)")
            }
        }
        print(failures == 0 ? "Applied \(changes.count) change(s)." : "\(failures) of \(changes.count) change(s) failed.")
        if failures > 0 { exitCode = 1 }
        await hostContainerRunnersInForeground(manager: manager)
    }

    @MainActor
    private static func handleExport(args: [String]) async {
        var output: String?
        if let index = args.firstIndex(where: { $0 == "-o" || $0 == "--output" }) {
            guard index + 1 < args.count else {
                print("Error: \(args[index]) requires a path")
                exitCode = 1
                return
            }
            output = args[index + 1]
        }

        let manager = RunnerManager()
        do {
            let yaml = try DeclarativeConfig.export(runners: manager.runners, settings: manager.currentSettings).yaml()
            if let output {
                try yaml.write(toFile: output, atomically: true, encoding: .utf8)
                print("Wrote \(manager.runners.count) runner(s) to \(output)")
            } else {
                print(yaml, terminator: "")
            }
        } catch {
            print("Error: \(error.localizedDescription)")
            exitCode = 1
        }
    }

    @MainActor
    private static func handleLogs(args: [String]) async {
        let command: LogsCommand
        switch LogsCommand.parse(args) {
        case .success(let parsed): command = parsed
        case .failure(let error):
            print("Error: \(error.text)")
            print(LogsCommand.usage)
            return
        }

        let manager = RunnerManager()
        guard let runner = manager.runner(named: command.runnerName) else {
            print("Error: runner '\(command.runnerName)' not found")
            return
        }

        let what = command.source == .output ? "logs" : command.source.displayName.lowercased() + " logs"
        var follower: LogFollower?

        if let current = manager.logPath(for: runner, source: command.source),
           FileManager.default.fileExists(atPath: current) {
            let tail = RunnerLogs.tail(of: current, count: command.lines)
            for line in tail.lines {
                print(line)
            }
            follower = LogFollower(path: current, offset: tail.endOffset)
        } else if command.follow {
            print("No \(what) yet for '\(runner.name)'; waiting for them…")
        } else {
            print("No \(what) yet for '\(runner.name)'.")
            return
        }
        guard command.follow else { return }

        setvbuf(stdout, nil, _IOLBF, 0)
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            // Diagnostics start a new file each time the runner restarts or runs a job.
            if let latest = manager.logPath(for: runner, source: command.source),
               latest != follower?.path,
               FileManager.default.fileExists(atPath: latest) {
                if follower != nil {
                    print("==> \((latest as NSString).lastPathComponent) <==")
                }
                follower = LogFollower(path: latest, offset: 0)
            }
            for line in follower?.readNewLines() ?? [] {
                print(line)
            }
        }
    }

    @MainActor
    private static func handleSchedule(args: [String]) async {
        let command: ScheduleCommand
        switch ScheduleCommand.parse(args) {
        case .success(let parsed): command = parsed
        case .failure(let error):
            print("Error: \(error.text)")
            print(ScheduleCommand.usage)
            return
        }

        let manager = RunnerManager()
        var settings = manager.currentSettings

        switch command {
        case .show:
            break
        case .setGlobal(let window):
            settings.quietHours = window
            manager.updateSettings(settings)
            print("Quiet hours set to \(window.displayRange) for all runners.")
        case .disableGlobal:
            if let current = settings.quietHours {
                settings.quietHours = QuietHours(enabled: false, start: current.start, end: current.end)
                manager.updateSettings(settings)
            }
            print("Global quiet hours turned off.")
        case .setRunner(let name, let window):
            guard let runner = manager.runner(named: name) else {
                print("Error: runner '\(name)' not found")
                return
            }
            manager.setQuietHours(window, for: runner.id)
            switch window {
            case nil: print("'\(name)' now follows the global schedule.")
            case let window? where window.enabled: print("'\(name)' quiet hours set to \(window.displayRange).")
            default: print("'\(name)' will not pause for quiet hours.")
            }
        }

        for line in autoPauseStatusLines(manager: manager) {
            print(line)
        }
        if command != .show {
            print("A running Mac Runner app applies this within a few seconds.")
        }
    }

    @MainActor
    private static func handleBattery(args: [String]) async {
        let command: BatteryCommand
        switch BatteryCommand.parse(args) {
        case .success(let parsed): command = parsed
        case .failure(let error):
            print("Error: \(error.text)")
            print(BatteryCommand.usage)
            return
        }

        let manager = RunnerManager()
        if case .set(let enabled, let threshold) = command {
            var settings = manager.currentSettings
            if let enabled { settings.pauseOnBattery = enabled }
            if let threshold { settings.batteryPauseThreshold = threshold }
            manager.updateSettings(settings)
        }

        let settings = manager.currentSettings
        print("Low-battery pause: \(settings.pauseOnBattery ? "on" : "off") (threshold \(settings.batteryPauseThreshold)%)")
        if let power = PowerSourceMonitor().currentState() {
            print("Battery: \(power.batteryLevel)% \(power.isOnBattery ? "(on battery)" : "(on AC power)")")
        } else {
            print("Battery: none detected on this Mac")
        }
    }

    @MainActor
    private static func handleSetup(args: [String]) async {
        if args.contains("--teardown") {
            await SetupWizard.runTeardown()
        } else {
            await SetupWizard.runSetup()
        }
    }

    @MainActor
    private static func handleUninstall(args: [String]) async {
        let dryRun = args.contains("--dry-run")
        let assumeYes = args.contains("--yes") || args.contains("-y")
        let includeApplication = args.contains("--include-app")
        let keepRunners = args.contains("--keep-runners")

        let config: RunnerConfig
        do {
            config = try ConfigService().loadConfig()
        } catch {
            print("Error: failed to load config: \(error.localizedDescription)")
            return
        }

        let service = UninstallService()
        let plan = service.plan(
            runners: config.runners,
            globalIsolationMode: config.settings.isolationMode,
            includeApplication: includeApplication
        )

        guard !plan.isEmpty else {
            print("Nothing to uninstall - no Mac Runner files found.")
            return
        }

        printPlan(plan, keepRunners: keepRunners)

        if dryRun {
            let size = ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)
            print("")
            print("Dry run: nothing was deleted. \(plan.items.count) item(s), \(size) would be freed.")
            return
        }

        if !assumeYes {
            print("")
            print("This cannot be undone. Continue? [y/N] ", terminator: "")
            guard let response = readLine()?.trimmingCharacters(in: .whitespaces).lowercased(),
                  response == "y" || response == "yes" else {
                print("Uninstall cancelled.")
                return
            }
        }

        // Stop anything still running so its workspace is not deleted mid-job.
        //
        // RunnerManager is built only when there is something to stop: constructing it
        // pulls in UNUserNotificationCenter, which traps when the CLI runs outside an app
        // bundle - the exact state a user is in when uninstalling after deleting the app.
        let runningRunners = config.runners.filter { $0.status == .running }
        if !runningRunners.isEmpty {
            let manager = RunnerManager()
            for runner in runningRunners {
                print("Stopping '\(runner.name)'...")
                try? await manager.stopRunner(runner.id)
            }
        }

        // Deregister from GitHub before the credentials are deleted, otherwise the
        // runners linger in repository settings as permanently offline entries.
        var deregistered: [String] = []
        var failedDeregistrations: [String] = []
        if !keepRunners {
            for runner in plan.runnersToDeregister {
                guard let ghId = runner.githubRunnerId else { continue }
                do {
                    try await GHCLIService.shared.deleteRunner(target: runner.target, githubRunnerId: ghId)
                    deregistered.append(runner.name)
                } catch {
                    failedDeregistrations.append("\(runner.name) (\(runner.repo))")
                }
            }
        }

        let report = service.execute(
            plan: plan,
            dryRun: false,
            deregistered: deregistered,
            failedDeregistrations: failedDeregistrations
        )

        printReport(report, service: service, includedApplication: includeApplication, keepRunners: keepRunners)
    }

    private static func printPlan(_ plan: UninstallPlan, keepRunners: Bool) {
        print("Mac Runner uninstall")
        print("")

        if !plan.activeRunnerNames.isEmpty {
            print("Running runners (will be stopped): \(plan.activeRunnerNames.joined(separator: ", "))")
            print("")
        }

        if !keepRunners && !plan.runnersToDeregister.isEmpty {
            print("Will deregister from GitHub:")
            for runner in plan.runnersToDeregister {
                print("  \(runner.name)  (\(runner.repo))")
            }
            print("")
        }

        print("Will delete:")
        let pathWidth = min(plan.items.map(\.path.count).max() ?? 0, 72)
        for item in plan.items {
            let size = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
            let path = abbreviate(item.path)
            let padded = path.padding(toLength: max(pathWidth, path.count), withPad: " ", startingAt: 0)
            print("  \(padded)  \(size.padding(toLength: 10, withPad: " ", startingAt: 0))  \(item.category.rawValue)")
        }

        let total = ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)
        print("")
        print("Total: \(plan.items.count) item(s), \(total)")
    }

    private static func printReport(
        _ report: UninstallReport,
        service: UninstallService,
        includedApplication: Bool,
        keepRunners: Bool
    ) {
        let size = ByteCountFormatter.string(fromByteCount: report.reclaimedBytes, countStyle: .file)
        print("")
        print("Removed \(report.removedPaths.count) item(s), freed \(size).")

        if !report.deregisteredRunners.isEmpty {
            print("Deregistered from GitHub: \(report.deregisteredRunners.joined(separator: ", "))")
        }

        if !report.failedDeregistrations.isEmpty {
            print("")
            print("Could not deregister: \(report.failedDeregistrations.joined(separator: ", "))")
            print("These remain listed as offline runners. Remove them from the repository's")
            print("Settings > Actions > Runners page.")
        }

        if !report.failedPaths.isEmpty {
            print("")
            print("Could not remove:")
            for path in report.failedPaths {
                print("  \(abbreviate(path))")
            }
        }

        if keepRunners {
            print("")
            print("Runners were left registered on GitHub (--keep-runners).")
        }

        if !includedApplication {
            print("")
            if service.isHomebrewManaged() {
                print("Local data is gone. To remove the app itself, run:")
                print("  brew uninstall --cask mac-runner")
            } else {
                print("Local data is gone. To remove the app itself, re-run with --include-app")
                print("or delete /Applications/MacRunner.app manually.")
            }
        }
    }

    /// Render a home-relative path as `~/...` so plan output stays readable.
    ///
    /// Matching must land on a path boundary: a bare prefix test rewrites
    /// `/Users/bobby/data` as `~by/data` for home `/Users/bob`. This list is what a user
    /// reads before confirming a destructive action, so every path shown must be exact.
    static func abbreviate(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        if path == home { return "~" }
        guard path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    private static func handleCleanup(args: [String]) async {
        let dryRun = args.contains("--dry-run")
        let includeSharedCaches = !args.contains("--workspaces-only")
        do {
            let config = try ConfigService().loadConfig()
            let report = try DiskCleanupService().cleanup(
                runners: config.runners,
                globalIsolationMode: config.settings.isolationMode,
                includeSharedCaches: includeSharedCaches,
                dryRun: dryRun
            )
            let size = ByteCountFormatter.string(fromByteCount: report.reclaimedBytes, countStyle: .file)
            print("\(dryRun ? "Would reclaim" : "Reclaimed") \(size) from \(report.removedPaths.count) item(s).")
            if !report.skippedRunnerNames.isEmpty {
                print("Skipped active runners: \(report.skippedRunnerNames.joined(separator: ", "))")
                if includeSharedCaches {
                    print("Shared CI caches were preserved while runners are active.")
                }
            }
        } catch {
            print("Error: \(error.localizedDescription)")
        }
    }

    // MARK: - Compute Node & Ephemeral macOS VMs

    @MainActor
    private static func handleVM(args: [String]) async {
        let command: VMCommand
        switch VMCommand.parse(args) {
        case .success(let parsed):
            command = parsed
        case .failure(let error):
            print("Error: \(error.text)")
            print(VMCommand.usage)
            exitCode = 1
            return
        }

        let savedCompute = try? ConfigService().loadConfig().settings.compute
        let configuredMaxSlots = savedCompute?.effectiveMaxVMSlots ?? MacOSVMConstants.maxConcurrentMacOSVMs
        let manager = MacOSVMManager(maxConcurrentVMs: configuredMaxSlots)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        do {
            switch command {
            case .list(let json):
                let vms = await manager.listVMs()
                if json {
                    let data = try encoder.encode(vms)
                    print(String(decoding: data, as: UTF8.self))
                    return
                }
                if vms.isEmpty {
                    print("No macOS VMs configured.")
                    return
                }
                let summary = await manager.slotSummary()
                print("macOS VMs (\(summary.activeSlots)/\(summary.maxSlots) Apple Silicon slots active):")
                for vm in vms {
                    let memGB = vm.profile.quota.memoryBytes / 1_073_741_824
                    let gpu = vm.profile.enableParavirtualizedGPU ? "Metal" : "no-gpu"
                    print("  \(vm.state.icon) \(vm.name)  [\(vm.state.rawValue)]  \(vm.profile.quota.vcpus) vCPU / \(memGB) GB / \(gpu) / net:\(vm.profile.securityPolicy.networkPolicy.mode.rawValue)  (\(vm.id.uuidString))")
                }

            case .create(let opts):
                let networkPolicy: VMNetworkPolicy
                if let egressInterface = opts.egressInterface {
                    let tunnel = EgressTunnelConfig(
                        provider: .wireguard,
                        interfaceName: egressInterface,
                        endpoint: opts.egressEndpoint
                    )
                    networkPolicy = VMNetworkPolicy(mode: opts.networkMode ?? .egressTunnel, egressTunnel: tunnel)
                } else if let explicitMode = opts.networkMode {
                    let tunnel = explicitMode == .egressTunnel ? EgressTunnelConfig.defaultDittoRelay : nil
                    networkPolicy = VMNetworkPolicy(mode: explicitMode, egressTunnel: tunnel)
                } else if let savedCompute {
                    networkPolicy = try savedCompute.effectiveNetworkPolicy()
                } else {
                    networkPolicy = .egressTunnelDefault
                }

                let gib: UInt64 = 1_073_741_824
                let (memBytes, memOverflow) = UInt64(opts.memoryGB).multipliedReportingOverflow(by: gib)
                let (diskBytes, diskOverflow) = UInt64(opts.diskGB).multipliedReportingOverflow(by: gib)
                guard !memOverflow, !diskOverflow else {
                    throw MacOSVMError.invalidQuota("Memory or disk size overflows supported quota range")
                }

                let profile = VMProfile(
                    name: opts.name,
                    baseImagePath: opts.baseImagePath,
                    auxiliaryStorageTemplatePath: opts.auxiliaryStoragePath,
                    hardwareModelPath: opts.hardwareModelPath,
                    quota: VMQuota(
                        vcpus: opts.vcpus,
                        memoryBytes: memBytes,
                        diskBytes: diskBytes
                    ),
                    securityPolicy: VMSecurityPolicy(
                        allowHostFolderMounts: false,
                        allowClipboardSharing: false,
                        wipeEphemeralDiskOnTeardown: true,
                        networkPolicy: networkPolicy
                    ),
                    enableParavirtualizedGPU: opts.enableGPU,
                    guestMacOSMajorVersion: opts.guestMacOSMajorVersion
                )
                let instance = try await manager.createVM(profile: profile)
                if opts.json {
                    let data = try encoder.encode(instance)
                    print(String(decoding: data, as: UTF8.self))
                } else {
                    print("Created VM '\(instance.name)' (\(instance.id.uuidString)) via \(instance.cloneMethod.rawValue).")
                }

            case .start(let target, let json):
                let instance = try await manager.startVM(namedOrID: target)
                if json {
                    let data = try encoder.encode(instance)
                    print(String(decoding: data, as: UTF8.self))
                } else {
                    print("Started VM '\(instance.name)' (\(instance.id.uuidString)).")
                    print("Hosting macOS VM in foreground; press Ctrl-C to stop cleanly.")
                }
                await hostMacOSVMInForeground(manager: manager, vmID: instance.id, name: instance.name)

            case .stop(let target, let force, let json):
                let instance = try await manager.stopVM(namedOrID: target, force: force)
                if json {
                    let data = try encoder.encode(instance)
                    print(String(decoding: data, as: UTF8.self))
                } else {
                    print("Stopped VM '\(instance.name)' (\(instance.id.uuidString)).")
                }

            case .destroy(let target, let force):
                try await manager.destroyVM(namedOrID: target, force: force)
                print("Destroyed VM '\(target)' and wiped ephemeral disk snapshot.")

            case .status(let target, let json):
                if let target {
                    guard let instance = await manager.vm(namedOrID: target) else {
                        throw MacOSVMError.vmNotFound(target)
                    }
                    if json {
                        let data = try encoder.encode(instance)
                        print(String(decoding: data, as: UTF8.self))
                    } else {
                        print("VM: \(instance.name) (\(instance.id.uuidString))")
                        print("  State: \(instance.state.rawValue)")
                        print("  Quota: \(instance.profile.quota.vcpus) vCPU, \(instance.profile.quota.memoryBytes / 1_073_741_824) GB RAM, \(instance.profile.quota.diskBytes / 1_073_741_824) GB disk")
                        print("  Network: \(instance.profile.securityPolicy.networkPolicy.mode.rawValue)")
                        print("  GPU: \(instance.profile.enableParavirtualizedGPU ? "Paravirtualized Metal" : "disabled")")
                        print("  Ephemeral disk: \(abbreviate(instance.ephemeralDiskPath)) (\(instance.cloneMethod.rawValue))")
                    }
                } else {
                    let summary = await manager.slotSummary()
                    if json {
                        let data = try encoder.encode(summary)
                        print(String(decoding: data, as: UTF8.self))
                    } else {
                        print("macOS VM Status")
                        print("  Active slots: \(summary.activeSlots)/\(summary.maxSlots) (\(summary.availableSlots) available)")
                        print("  Total VMs: \(summary.totalVMs)")
                        if !summary.runningVMNames.isEmpty {
                            print("  Running: \(summary.runningVMNames.joined(separator: ", "))")
                        }
                    }
                }
            }
        } catch {
            print("Error: \(error.localizedDescription)")
            exitCode = 1
        }
    }

    @MainActor
    private static func handleAttest(args: [String]) async {
        let command: AttestCommand
        switch AttestCommand.parse(args) {
        case .success(let parsed):
            command = parsed
        case .failure(let error):
            print("Error: \(error.text)")
            print(AttestCommand.usage)
            exitCode = 1
            return
        }

        do {
            let savedCompute = try? ConfigService().loadConfig().settings.compute
            let maxSlots = savedCompute?.effectiveMaxVMSlots ?? MacOSVMConstants.maxConcurrentMacOSVMs
            let slots = MacOSVMManager.readPersistedSlotSummary(maxSlots: maxSlots)
            let capabilities = HardwareProbeService.collectCapabilities(
                activeVMSlots: slots.activeSlots,
                configuredMaxVMSlots: maxSlots,
                operatingMode: command.operatingMode
            )
            let benchmark = command.includeBenchmark ? HardwareProbeService.runBenchmark() : nil
            let attestationService = HardwareAttestationService()
            let posture = HostSecurityVerifier.collectPosture(
                attestationService: attestationService,
                enforceDenyAttach: false,
                vmLockdownCompliant: true,
                expectedTeamID: command.expectedTeamID
            )
            let report = try attestationService.attest(
                capabilities: capabilities,
                benchmark: benchmark,
                challengeNonce: command.challengeNonce,
                hostSecurityPosture: posture,
                securityTier: command.targetTier
            )

            if command.json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(report)
                print(String(decoding: data, as: UTF8.self))
            } else {
                print("Apple Silicon Hardware Attestation")
                print("  Node ID: \(report.payload.nodeId)")
                print("  Key backing: \(report.payload.keyBacking.rawValue)")
                print("  Security tier: \(report.payload.securityTier.displayName)")
                print("  Tier 2 eligible: \(report.payload.tier2Eligible ? "yes" : "no")")
                if !report.payload.blockingReasons.isEmpty {
                    print("  Blocking reasons: \(report.payload.blockingReasons.joined(separator: ", "))")
                }
                if let sha = report.payload.runnerBinarySHA256 {
                    print("  Binary SHA-256: \(sha)")
                }
                print("  Hardware fingerprint: \(report.payload.hardwareFingerprint)")
                if let nonce = report.payload.challengeNonce {
                    print("  Challenge nonce: \(nonce)")
                }
                print("  Signature (\(report.signatureAlgorithm)): \(report.signatureBase64)")
                print("  Public Key (PEM):\n\(report.publicKeyPEM)")
            }
        } catch {
            print("Error: \(error.localizedDescription)")
            exitCode = 1
        }
    }

    @MainActor
    private static func handleSecurityCheck(args: [String]) async {
        let command: SecurityCheckCommand
        switch SecurityCheckCommand.parse(args) {
        case .success(let parsed):
            command = parsed
        case .failure(let error):
            print("Error: \(error.text)")
            print(SecurityCheckCommand.usage)
            exitCode = 1
            return
        }

        let attestationService = HardwareAttestationService()
        let posture = HostSecurityVerifier.collectPosture(
            attestationService: attestationService,
            enforceDenyAttach: false,
            vmLockdownCompliant: true,
            expectedTeamID: command.expectedTeamID,
            mdmAttestationCertPath: command.mdmCertPath,
            mdmPinnedRootCertPath: command.mdmRootCertPath
        )
        let reasons = posture.blockingReasons(
            for: command.targetTier,
            expectedTeamID: command.expectedTeamID
        )
        let satisfied = reasons.isEmpty
        let report = SecurityCheckReport(
            schemaVersion: SecurityCheckReport.currentSchemaVersion,
            requestedTier: command.targetTier,
            satisfied: satisfied,
            highestEligibleTier: posture.highestEligibleTier,
            blockingReasons: reasons,
            posture: posture
        )

        if command.json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(report) {
                print(String(decoding: data, as: UTF8.self))
            }
        } else {
            let verdict = satisfied ? "PASS" : "BLOCKED"
            print("mac-runner Host Security Check [\(command.targetTier.displayName)]: \(verdict)")
            print("  Highest eligible tier: \(posture.highestEligibleTier.displayName)")
            print("  SIP: \(posture.sip.isStrictlyEnabled ? "strictly enabled" : "NOT strictly enabled") (raw=\(posture.sip.rawConfig.map { String(format: "0x%X", $0) } ?? "n/a"), source=\(posture.sip.source))")
            print("  SSV: \(posture.ssv.isSealed ? "sealed" : "NOT sealed") (auth-root=\(posture.ssv.authenticatedRootEnabled), root-snapshot=\(posture.ssv.rootMountedFromSealedSnapshot))")
            print("  Boot Security: \(posture.bootSecurity.rawValue) (source=\(posture.bootSecuritySource))")
            print("  Code Signature: valid=\(posture.codeSignature.isValid), hardenedRuntime=\(posture.codeSignature.isHardenedRuntime), get-task-allow=\(posture.codeSignature.hasGetTaskAllow), teamID=\(posture.codeSignature.teamIdentifier ?? "none")")
            print("  Anti-Tamper (P_TRACED): \(posture.debuggerAttached ? "DEBUGGER ATTACHED" : "clean")")
            print("  Secure Enclave: available=\(posture.secureEnclaveAvailable), keyBacked=\(posture.secureEnclaveKeyBacked)")
            print("  MDM / ADE: enrolled=\(posture.mdm.isEnrolled), adeSupervised=\(posture.mdm.isADESupervised), certChainValid=\(posture.mdm.attestationCertificateChainValid)")
            print("  Self-Hostable Isolation: userspaceNet=\(posture.userspaceNetworkIsolated), egressRelay=\(posture.egressRelayEnforced) (\(posture.egressPolicy.rawValue)), unprivilegedUser=\(posture.unprivilegedWorkerUser), seatbeltSandbox=\(posture.seatbeltSandboxActive), publicPoolReady=\(posture.publicPoolIsolationReady)")
            if !reasons.isEmpty {
                print("  Blocking reasons:")
                for reason in reasons {
                    print("    - \(reason)")
                }
            }
        }

        if !satisfied {
            exitCode = 1
        }
    }

    @MainActor
    private static func handleSandboxProfile(args: [String]) async {
        if args.contains("--help") || args.contains("-h") {
            print(SandboxProfileCommand.usage)
            return
        }
        let command: SandboxProfileCommand
        switch SandboxProfileCommand.parse(args) {
        case .success(let parsed):
            command = parsed
        case .failure(let error):
            writeStderr("Error: \(error.text)\n\(SandboxProfileCommand.usage)\n")
            exitCode = 1
            return
        }

        do {
            let profile = try WorkerSandbox.generateSeatbeltProfile(config: command.toSandboxConfig())
            if let outputPath = command.outputPath {
                let url = URL(fileURLWithPath: outputPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try profile.write(to: url, atomically: true, encoding: .utf8)
                print("Wrote Seatbelt sandbox profile to \(outputPath)")
            } else {
                print(profile, terminator: "")
            }
        } catch {
            writeStderr("Error: \(error.localizedDescription)\n")
            exitCode = 1
        }
    }

    @MainActor
    private static func handleInstallDaemon(args: [String]) async {
        if args.contains("--help") || args.contains("-h") {
            print(InstallDaemonCommand.usage)
            return
        }
        let command: InstallDaemonCommand
        switch InstallDaemonCommand.parse(args) {
        case .success(let parsed):
            command = parsed
        case .failure(let error):
            writeStderr("Error: \(error.text)\n\(InstallDaemonCommand.usage)\n")
            exitCode = 1
            return
        }

        do {
            let bundle = try WorkerSandbox.generateDaemonBundle(
                config: command.toSandboxConfig(),
                daemonLabel: command.daemonLabel
            )
            if let outputDir = command.outputDir {
                let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                let sbURL = dirURL.appendingPathComponent("worker.sb")
                let plistURL = dirURL.appendingPathComponent("\(bundle.daemonLabel).plist")
                let pfURL = dirURL.appendingPathComponent("\(bundle.daemonLabel).pf.conf")
                let scriptURL = dirURL.appendingPathComponent("install-\(bundle.serviceUser).sh")
                try bundle.seatbeltProfile.write(to: sbURL, atomically: true, encoding: .utf8)
                try bundle.launchDaemonPlist.write(to: plistURL, atomically: true, encoding: .utf8)
                try bundle.pfEgressRules.write(to: pfURL, atomically: true, encoding: .utf8)
                try bundle.setupScript.write(to: scriptURL, atomically: true, encoding: .utf8)
                _ = Darwin.chmod(scriptURL.path, 0o755)
                if !command.json {
                    print("Generated daemon bundle in \(outputDir):")
                    print("  Seatbelt profile:   \(sbURL.path)")
                    print("  LaunchDaemon plist: \(plistURL.path)")
                    print("  pf egress anchor:   \(pfURL.path)")
                    print("  Setup script:       \(scriptURL.path)")
                }
            }
            if command.json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(bundle)
                print(String(decoding: data, as: UTF8.self))
            } else if command.outputDir == nil {
                print("# === Seatbelt Profile (\(bundle.seatbeltProfilePath)) ===")
                print(bundle.seatbeltProfile)
                print("# === LaunchDaemon Plist (\(bundle.launchDaemonPlistPath)) ===")
                print(bundle.launchDaemonPlist)
                print("# === Companion pf Egress Anchor (\(bundle.pfEgressAnchorPath)) ===")
                print(bundle.pfEgressRules)
                print("# === Service User Setup Script (run as root) ===")
                print(bundle.setupScript)
            }
        } catch {
            writeStderr("Error: \(error.localizedDescription)\n")
            exitCode = 1
        }
    }

    @MainActor
    private static func handleProbe(args: [String]) async {
        let command: ProbeCommand
        switch ProbeCommand.parse(args) {
        case .success(let parsed):
            command = parsed
        case .failure(let error):
            print("Error: \(error.text)")
            print(ProbeCommand.usage)
            exitCode = 1
            return
        }

        do {
            let savedCompute = try? ConfigService().loadConfig().settings.compute
            let maxSlots = savedCompute?.effectiveMaxVMSlots ?? MacOSVMConstants.maxConcurrentMacOSVMs
            let node = ComputeNode(
                vmManager: MacOSVMManager(maxConcurrentVMs: maxSlots),
                operatingMode: command.operatingMode
            )
            let report = try await node.probe(
                includeBenchmark: !command.skipBenchmark,
                challengeNonce: command.challengeNonce,
                operatingMode: command.operatingMode
            )

            if command.json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(report)
                print(String(decoding: data, as: UTF8.self))
            } else {
                let cap = report.capabilities
                let memGB = String(format: "%.1f", Double(cap.unifiedMemoryBytes) / 1_073_741_824.0)
                print("mac-runner Hardware Probe")
                print("  Chip: \(cap.chipModel) (\(cap.architecture))")
                print("  Cores: \(cap.totalPhysicalCores) physical (\(cap.performanceCores)P / \(cap.efficiencyCores)E)")
                print("  Unified memory: \(memGB) GB")
                print("  macOS: \(cap.macOSVersion)")
                if let gpu = cap.metalDeviceName {
                    let wsGB = cap.metalRecommendedMaxWorkingSetBytes.map {
                        String(format: " (max working set %.1f GB)", Double($0) / 1_073_741_824.0)
                    } ?? ""
                    print("  Metal GPU: \(gpu)\(wsGB)")
                } else {
                    print("  Metal GPU: unavailable")
                }
                print("  macOS VM slots: \(cap.availableVMSlots)/\(cap.maxVMSlots) available (\(cap.activeVMSlots) active)")
                print("  Operating mode: \(cap.operatingMode.rawValue)")
                if let bench = report.benchmark {
                    print("  Benchmark:")
                    print("    CPU: \(String(format: "%.0f", bench.cpuOpsPerSecond)) ops/s (\(String(format: "%.1f", bench.cpuElapsedMs)) ms)")
                    print("    Memory bandwidth: \(String(format: "%.2f", bench.memoryBandwidthGBPerSec)) GB/s (\(String(format: "%.1f", bench.memoryElapsedMs)) ms)")
                    if bench.metalAvailable, let gflops = bench.metalGFLOPS {
                        print("    Metal compute: \(String(format: "%.2f", gflops)) GFLOPS (\(String(format: "%.1f", bench.metalElapsedMs ?? 0)) ms)")
                    } else {
                        print("    Metal compute: skipped/unavailable")
                    }
                }
                if let attest = report.attestation {
                    print("  Node ID: \(attest.payload.nodeId) (\(attest.payload.keyBacking.rawValue))")
                }
            }
        } catch {
            print("Error: \(error.localizedDescription)")
            exitCode = 1
        }
    }

    /// Keeps the CLI process alive while hosting a `Virtualization.framework` macOS VM
    /// and reconciles its registry state cleanly on SIGINT/SIGTERM.
    @MainActor
    private static func hostMacOSVMInForeground(manager: MacOSVMManager, vmID: UUID, name: String) async {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        var stopRequested = false
        sigInt.setEventHandler { stopRequested = true }
        sigTerm.setEventHandler { stopRequested = true }
        sigInt.resume()
        sigTerm.resume()
        defer {
            sigInt.cancel()
            sigTerm.cancel()
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
        }

        while !stopRequested {
            guard let current = await manager.reconcileRunningState(for: vmID), current.state == .running else {
                print("VM '\(name)' exited.")
                break
            }
            try? await Task.sleep(for: .milliseconds(500))
        }

        if stopRequested {
            print("\nStopping VM '\(name)'...")
            do {
                _ = try await manager.stopVM(namedOrID: vmID.uuidString, force: false)
                print("VM '\(name)' stopped.")
            } catch {
                print("Graceful stop failed for VM '\(name)': \(error.localizedDescription). Attempting force-stop...")
                do {
                    _ = try await manager.stopVM(namedOrID: vmID.uuidString, force: true)
                    print("VM '\(name)' force-stopped.")
                } catch let forceError {
                    print("Error: failed to stop VM '\(name)': \(forceError.localizedDescription)")
                    exitCode = 1
                }
            }
        }
    }

    @MainActor
    private static func handleSidecar(args: [String]) async {
        if args.contains("--help") || args.contains("-h") {
            print(SidecarCommand.usage)
            return
        }

        let command: SidecarCommand
        switch SidecarCommand.parse(args) {
        case .success(let parsed):
            command = parsed
        case .failure(let error):
            writeStderr("Error: \(error.text)\n\(SidecarCommand.usage)\n")
            exitCode = 1
            return
        }
        if command.sandbox && !WorkerSandbox.isCurrentProcessSandboxed() {
            do {
                let profilePath: String
                var tempProfileURL: URL?
                if let explicitPath = command.sandboxProfilePath {
                    profilePath = explicitPath
                } else {
                    let config = WorkerSandboxConfig(
                        leaseDataRoot: command.leaseDataRoot,
                        workerBinaryPath: CommandLine.arguments.first,
                        allowLoopbackIPC: true
                    )
                    let profile = try WorkerSandbox.generateSeatbeltProfile(config: config)
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("mac-runner-sidecar-\(UUID().uuidString).sb")
                    try profile.write(to: tmp, atomically: true, encoding: .utf8)
                    _ = Darwin.chmod(tmp.path, 0o600)
                    tempProfileURL = tmp
                    profilePath = tmp.path
                }
                defer {
                    if let tempProfileURL {
                        try? FileManager.default.removeItem(at: tempProfileURL)
                    }
                }
                guard let executablePath = CommandLine.arguments.first else {
                    writeStderr("Error: could not resolve mac-runner executable path for --sandbox launch\n")
                    exitCode = 1
                    return
                }
                // Filter out --sandbox / --sandbox-profile before re-executing inside Seatbelt
                // while preserving SIDECAR_TOKEN in the child environment only.
                let process = Process()
                process.executableURL = URL(fileURLWithPath: WorkerSandbox.sandboxExecPath)
                var childArgs = ["-f", profilePath, executablePath, "sidecar"]
                var idx = 0
                while idx < args.count {
                    if args[idx] == "--sandbox" {
                        idx += 1
                    } else if args[idx] == "--sandbox-profile" {
                        idx += 2
                    } else {
                        childArgs.append(args[idx])
                        idx += 1
                    }
                }
                process.arguments = childArgs
                try process.run()
                process.waitUntilExit()
                exitCode = process.terminationStatus
                return
            } catch {
                writeStderr("Error launching sandboxed sidecar: \(error.localizedDescription)\n")
                exitCode = 1
                return
            }
        }

        // Scrub SIDECAR_TOKEN from the process environment immediately after reading it
        // so spawned child subprocesses cannot inherit the bearer secret.
        _ = unsetenv("SIDECAR_TOKEN")

        let config = SidecarConfiguration(
            port: command.port,
            token: command.token,
            exitOnStdinEOF: command.exitOnStdinEOF,
            parentPID: command.parentPID,
            operatingMode: command.operatingMode,
            version: version,
            expectedTeamID: command.expectedTeamID
        )
        let server = SidecarServer(configuration: config)

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        sigIntSource.setEventHandler {
            Task { await server.stop() }
        }
        sigTermSource.setEventHandler {
            Task { await server.stop() }
        }
        sigIntSource.resume()
        sigTermSource.resume()
        defer {
            sigIntSource.cancel()
            sigTermSource.cancel()
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
        }

        do {
            let ready = try await server.start()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(ready)
            if let line = String(data: data, encoding: .utf8) {
                print(line)
                fflush(stdout)
            }
            await server.waitUntilStopped()
        } catch {
            writeStderr("Error: \(error.localizedDescription)\n")
            exitCode = 1
        }
    }

    @MainActor
    private static func handleWorker(args: [String]) async {
        if args.contains("--help") || args.contains("-h") {
            print(WorkerCommand.usage)
            return
        }

        let command: WorkerCommand
        switch WorkerCommand.parse(args) {
        case .success(let parsed):
            command = parsed
        case .failure(let error):
            writeStderr("Error: \(error.text)\n\(WorkerCommand.usage)\n")
            exitCode = 1
            return
        }

        // Always scrub DITTO_API_TOKEN before leaving handleWorker (including sandbox setup errors).
        // The sandbox branch also scrubs immediately after process.run() so the child inherits it
        // while minimizing the launcher's exposure window.
        defer { _ = unsetenv("DITTO_API_TOKEN") }

        if command.sandbox && !WorkerSandbox.isCurrentProcessSandboxed() {
            do {
                try FileManager.default.createDirectory(
                    atPath: command.leaseRoot,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let profilePath: String
                var tempProfileURL: URL?
                if let explicitPath = command.sandboxProfilePath {
                    guard command.accessPolicy != .publicPool else {
                        writeStderr("Error: --sandbox-profile is not supported with --access-policy public_pool\n")
                        exitCode = 1
                        return
                    }
                    profilePath = explicitPath
                } else {
                    let config = command.makeSandboxConfig(workerBinaryPath: CommandLine.arguments.first)
                    var profile = try WorkerSandbox.generateSeatbeltProfile(config: config)
                    if let readyPath = command.readyFilePath {
                        try WorkerSandbox.validateSandboxPath(readyPath, label: "readyFilePath", forbidUserHomes: true)
                        let canonReady = WorkerSandbox.canonicalPath(readyPath)
                        let canonReadyDir = (canonReady as NSString).deletingLastPathComponent
                        profile += "\n;; Explicit --ready-file output target\n"
                        profile += "(allow file-read* file-write* (literal \"\(canonReady)\") (subpath \"\(canonReadyDir)\"))\n"
                    }
                    if let caCertPath = command.relayTLSCACertPath {
                        try WorkerSandbox.validateSandboxPath(caCertPath, label: "relayTLSCACertPath", forbidUserHomes: true)
                        let canonCA = WorkerSandbox.canonicalPath(caCertPath)
                        profile += "\n;; Explicit --relay-ca-cert trust anchor (read-only)\n"
                        profile += "(allow file-read* (literal \"\(canonCA)\"))\n"
                    }
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("mac-runner-worker-\(UUID().uuidString).sb")
                    try profile.write(to: tmp, atomically: true, encoding: .utf8)
                    _ = Darwin.chmod(tmp.path, 0o600)
                    tempProfileURL = tmp
                    profilePath = tmp.path
                }
                defer {
                    if let tempProfileURL {
                        try? FileManager.default.removeItem(at: tempProfileURL)
                    }
                }
                guard let executablePath = CommandLine.arguments.first else {
                    writeStderr("Error: could not resolve mac-runner executable path for --sandbox launch\n")
                    exitCode = 1
                    return
                }

                // Filter out --sandbox / --sandbox-profile before re-executing inside Seatbelt
                // while preserving DITTO_API_TOKEN strictly in the child environment.
                var childArgs = ["-f", profilePath, executablePath, "worker"]
                var idx = 0
                while idx < args.count {
                    if args[idx] == "--sandbox" {
                        idx += 1
                    } else if args[idx] == "--sandbox-profile" {
                        idx += 2
                    } else {
                        childArgs.append(args[idx])
                        idx += 1
                    }
                }

                // Install SIGINT/SIGTERM forwarding BEFORE spawning the child so a signal arriving
                // during launch cannot kill the launcher and orphan the sandboxed worker.
                // Installed via a nonisolated helper so Swift 6 @MainActor isolation checks
                // never trap (SIGTRAP) when the DispatchSource fires on a background queue.
                // We spawn via posix_spawn and wait with WNOWAIT so the child PID stays reserved
                // until signalForwarder is detached and cancelled before waitpid() reaps it.
                let signalForwarder = ChildSignalForwarder()
                let childSignalSources = Self.installChildForwardingSignalSources(forwarder: signalForwarder)
                var signalSourcesCancelled = false
                let cleanupSignals: () -> [Int32] = {
                    let buffered = signalForwarder.detachChild()
                    if !signalSourcesCancelled {
                        signalSourcesCancelled = true
                        Self.cancelSignalSources(childSignalSources)
                    }
                    return buffered
                }
                defer {
                    _ = cleanupSignals()
                }

                let childPID: pid_t
                do {
                    childPID = try Self.spawnSandboxedChild(
                        executablePath: WorkerSandbox.sandboxExecPath,
                        arguments: childArgs,
                        environment: ProcessInfo.processInfo.environment
                    )
                } catch {
                    let bufferedSignals = cleanupSignals()
                    if let interruptedSig = bufferedSignals.first {
                        exitCode = Self.handleLaunchFailureWithBufferedSignal(interruptedSig)
                        return
                    }
                    throw error
                }
                // Scrub DITTO_API_TOKEN from the long-lived launcher immediately after the
                // child inherits it so parent process inspection/core dumps cannot expose it.
                _ = unsetenv("DITTO_API_TOKEN")
                signalForwarder.attachChild(pid: childPID)

                exitCode = Self.waitAndReapChild(pid: childPID) {
                    _ = cleanupSignals()
                }
                return
            } catch {
                writeStderr("Error launching sandboxed worker: \(error.localizedDescription)\n")
                exitCode = 1
                return
            }
        }

        // Scrub DITTO_API_TOKEN from process environment immediately after parsing
        // so spawned child job processes can NEVER inherit the bearer secret.
        _ = unsetenv("DITTO_API_TOKEN")

        do {
            let daemon = try WorkerDaemon(config: command.toDaemonConfig())

            // Installed via a nonisolated helper so Swift 6 @MainActor isolation checks
            // never trap (SIGTRAP) when SIGINT/SIGTERM arrives on a background queue.
            let daemonSignalSources = Self.installWorkerStopSignalSources(daemon: daemon)
            defer {
                Self.cancelSignalSources(daemonSignalSources)
            }

            let ready = try await daemon.run()
            if command.selfTestRelay {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(ready)
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
            }
        } catch {
            writeStderr("Error: \(error.localizedDescription)\n")
            exitCode = 1
        }
    }

    /// Synchronized signal forwarder that buffers SIGINT/SIGTERM arriving while a sandboxed
    /// child process is spawning, delivers them only while the child is attached and alive,
    /// and returns any undelivered buffered signals on detach (e.g. if launch fails).
    final class ChildSignalForwarder: @unchecked Sendable {
        private let lock = NSLock()
        private var childPID: pid_t?
        private var isDetached = false
        private var pendingSignals: [Int32] = []
        private let deliverSignal: @Sendable (pid_t, Int32) -> Void

        init(deliverSignal: @escaping @Sendable (pid_t, Int32) -> Void = { pid, sig in
            _ = Darwin.kill(pid, sig)
        }) {
            self.deliverSignal = deliverSignal
        }

        func handleSignal(_ sig: Int32) {
            lock.lock()
            defer { lock.unlock() }
            guard !isDetached else { return }
            if let pid = childPID {
                deliverSignal(pid, sig)
            } else if !pendingSignals.contains(sig) {
                pendingSignals.append(sig)
            }
        }

        func attachChild(pid: pid_t) {
            lock.lock()
            defer { lock.unlock() }
            guard !isDetached else { return }
            childPID = pid
            let buffered = pendingSignals
            pendingSignals.removeAll()
            for sig in buffered {
                deliverSignal(pid, sig)
            }
        }

        /// Stops signal forwarding to prevent signaling a reaped or reused PID, and returns
        /// any buffered signals that arrived before a child PID was attached.
        @discardableResult
        func detachChild() -> [Int32] {
            lock.lock()
            defer { lock.unlock() }
            isDetached = true
            childPID = nil
            let buffered = pendingSignals
            pendingSignals.removeAll()
            return buffered
        }
    }

    /// Spawns a sandboxed child process via `posix_spawn`, resetting `SIGINT`/`SIGTERM`
    /// to `SIG_DFL` in the child and scrubbing temporary environment buffers before returning.
    nonisolated static func spawnSandboxedChild(
        executablePath: String,
        arguments: [String],
        environment: [String: String]
    ) throws -> pid_t {
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM)
        }
        defer { _ = posix_spawnattr_destroy(&attr) }

        var defaultSigSet = sigset_t()
        sigemptyset(&defaultSigSet)
        sigaddset(&defaultSigSet, SIGINT)
        sigaddset(&defaultSigSet, SIGTERM)
        _ = posix_spawnattr_setsigdefault(&attr, &defaultSigSet)
        _ = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF))

        func duplicateCStrings(_ strings: [String], scrubOnFree: Bool) throws -> [UnsafeMutablePointer<CChar>?] {
            var pointers: [UnsafeMutablePointer<CChar>?] = []
            pointers.reserveCapacity(strings.count + 1)
            for str in strings {
                guard let dup = strdup(str) else {
                    for ptr in pointers {
                        if let ptr {
                            if scrubOnFree {
                                let len = strlen(ptr)
                                _ = memset_s(ptr, len, 0, len)
                            }
                            free(ptr)
                        }
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM)
                }
                pointers.append(dup)
            }
            pointers.append(nil)
            return pointers
        }

        let argvStrings = [executablePath] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let cArgv = try duplicateCStrings(argvStrings, scrubOnFree: false)
        defer {
            for ptr in cArgv {
                free(ptr)
            }
        }
        let cEnvp = try duplicateCStrings(envStrings, scrubOnFree: true)
        defer {
            for ptr in cEnvp {
                if let ptr {
                    let len = strlen(ptr)
                    _ = memset_s(ptr, len, 0, len)
                    free(ptr)
                }
            }
        }

        var childPID: pid_t = 0
        let spawnErr = posix_spawn(&childPID, executablePath, nil, &attr, cArgv, cEnvp)
        guard spawnErr == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: spawnErr) ?? .EIO)
        }
        return childPID
    }

    /// Waits for `pid` to exit WITHOUT reaping it (`WNOWAIT`) so the OS cannot reuse `pid`
    /// while signal forwarding is active, invokes `beforeReap()` to detach signal forwarding
    /// under lock and cancel signal sources, and only then calls `waitpid()` to reap the child.
    nonisolated static func waitAndReapChild(
        pid: pid_t,
        beforeReap: () -> Void
    ) -> Int32 {
        var info = siginfo_t()
        while true {
            let res = Darwin.waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
            if res == 0 { break }
            if errno == EINTR { continue }
            break
        }

        beforeReap()

        var status: Int32 = 0
        while Darwin.waitpid(pid, &status, 0) < 0 {
            if errno == EINTR { continue }
            return 1
        }
        let signalBits = status & 0x7F
        if signalBits == 0 {
            return (status >> 8) & 0xFF
        }
        return 128 + signalBits
    }

    /// Replays a buffered SIGINT/SIGTERM after default signal dispositions have been restored
    /// when sandboxed child launch fails, returning the conventional `128 + sig` exit code if
    /// signal delivery returns (e.g. under a custom test hook).
    nonisolated static func handleLaunchFailureWithBufferedSignal(
        _ sig: Int32,
        replaySignal: (Int32) -> Void = { _ = Darwin.raise($0) }
    ) -> Int32 {
        replaySignal(sig)
        return 128 + sig
    }

    /// Installs `SIGINT` and `SIGTERM` handlers outside `@MainActor` isolation before child spawn.
    /// Uses a no-op `sigaction` with `SA_RESTART` rather than `SIG_IGN` so `execve` resets the
    /// child's signal disposition to `SIG_DFL` (ensuring early forwarded signals are not ignored).
    nonisolated static func installChildForwardingSignalSources(
        forwarder: ChildSignalForwarder
    ) -> [DispatchSourceSignal] {
        let signals: [Int32] = [SIGINT, SIGTERM]
        let queue = DispatchQueue.global(qos: .userInitiated)
        return signals.map { sig in
            var sa = sigaction()
            sa.__sigaction_u.__sa_handler = { _ in }
            sigemptyset(&sa.sa_mask)
            sa.sa_flags = SA_RESTART
            _ = sigaction(sig, &sa, nil)

            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler {
                forwarder.handleSignal(sig)
            }
            source.resume()
            return source
        }
    }

    /// Installs `SIGINT` and `SIGTERM` handlers outside `@MainActor` isolation so requesting
    /// graceful `WorkerDaemon` drain never triggers Swift 6 `@MainActor` `SIGTRAP` aborts.
    nonisolated static func installWorkerStopSignalSources(daemon: WorkerDaemon) -> [DispatchSourceSignal] {
        let signals: [Int32] = [SIGINT, SIGTERM]
        let queue = DispatchQueue.global(qos: .userInitiated)
        return signals.map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler {
                Task {
                    await daemon.requestStop()
                }
            }
            source.resume()
            return source
        }
    }

    nonisolated static func cancelSignalSources(_ sources: [DispatchSourceSignal]) {
        for source in sources {
            source.cancel()
        }
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)
    }

    private static func writeStderr(_ message: String) {
        if let data = message.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
