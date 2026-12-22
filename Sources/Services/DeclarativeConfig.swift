import Foundation
import Yams

/// A declarative description of the runners (and a few global settings) a Mac
/// should have — `.mac-runner.yml` — applied with `mac-runner apply`.
///
/// ```yaml
/// version: 1
/// settings:
///   isolation: user
///   quiet-hours: { start: "22:00", end: "06:00" }
/// runners:
///   - name: mac-runner-ci
///     repo: omniaura/mac-runner
///     labels: [macos, swift]
///     count: 2            # mac-runner-ci-1, mac-runner-ci-2
///   - name: org-builder
///     org: omniaura
///     isolation: container
///     enable-gui: false
///     open-files: 65536
///     quiet-hours: never
/// ```
struct DeclarativeConfig: Codable, Equatable {
    var version: Int?
    var settings: SettingsSpec?
    var runners: [RunnerSpec]
    var compute: ComputeSpec?
    var egressTunnel: EgressTunnelConfig?
    var egressPolicy: EgressPolicy?
    var securityTier: SecurityTier?
    var expectedTeamID: String?

    enum CodingKeys: String, CodingKey {
        case version, settings, runners, compute
        case egressTunnel = "egress_tunnel"
        case egressPolicy = "egress_policy"
        case securityTier = "security_tier"
        case expectedTeamID = "expected_team_id"
    }

    struct ComputeSpec: Codable, Equatable {
        var operatingMode: NodeOperatingMode?
        var maxVMSlots: Int?
        var networkMode: VMNetworkMode?
        var egressTunnel: EgressTunnelConfig?
        var egressPolicy: EgressPolicy?
        var securityTier: SecurityTier?
        var expectedTeamID: String?

        enum CodingKeys: String, CodingKey {
            case operatingMode = "operating-mode"
            case maxVMSlots = "max-vm-slots"
            case networkMode = "network-mode"
            case egressTunnel = "egress_tunnel"
            case egressPolicy = "egress_policy"
            case securityTier = "security_tier"
            case expectedTeamID = "expected_team_id"
        }
    }

    init(
        version: Int? = nil,
        settings: SettingsSpec? = nil,
        runners: [RunnerSpec],
        compute: ComputeSpec? = nil,
        egressTunnel: EgressTunnelConfig? = nil,
        egressPolicy: EgressPolicy? = nil,
        securityTier: SecurityTier? = nil,
        expectedTeamID: String? = nil
    ) {
        self.version = version
        self.settings = settings
        self.runners = runners
        self.compute = compute
        self.egressTunnel = egressTunnel
        self.egressPolicy = egressPolicy
        self.securityTier = securityTier
        self.expectedTeamID = expectedTeamID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version)
        settings = try container.decodeIfPresent(SettingsSpec.self, forKey: .settings)
        runners = try container.decodeIfPresent([RunnerSpec].self, forKey: .runners) ?? []
        compute = try container.decodeIfPresent(ComputeSpec.self, forKey: .compute)
        egressTunnel = try container.decodeIfPresent(EgressTunnelConfig.self, forKey: .egressTunnel)
        egressPolicy = try container.decodeIfPresent(EgressPolicy.self, forKey: .egressPolicy)
        securityTier = try container.decodeIfPresent(SecurityTier.self, forKey: .securityTier)
        expectedTeamID = try container.decodeIfPresent(String.self, forKey: .expectedTeamID)
    }

    /// Resolves the wire-level egress routing policy (defaults to `.dittoRelay`).
    func resolvedEgressPolicy() -> EgressPolicy {
        compute?.egressPolicy ?? egressPolicy ?? .dittoRelay
    }

    /// Resolves the configured compute security tier (defaults to `.tier1Standard`).
    func resolvedSecurityTier() -> SecurityTier {
        compute?.securityTier ?? securityTier ?? .tier1Standard
    }

    /// Resolves the optional pinned Apple Developer ID Team ID.
    func resolvedExpectedTeamID() -> String? {
        let raw = compute?.expectedTeamID ?? expectedTeamID
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// Resolves the effective VM network policy from optional `compute` / `egress_tunnel` sections,
    /// inheriting omitted network fields from `current` before applying defaults.
    func resolvedVMNetworkPolicy(inheriting current: ComputeSettings? = nil) throws -> VMNetworkPolicy {
        let explicitTunnel = compute?.egressTunnel ?? egressTunnel
        let explicitMode = compute?.networkMode

        let effectiveTunnel: EgressTunnelConfig?
        let effectiveMode: VMNetworkMode

        if let explicitMode {
            effectiveMode = explicitMode
            effectiveTunnel = explicitMode == .egressTunnel ? (explicitTunnel ?? current?.egressTunnel ?? .defaultDittoRelay) : explicitTunnel
        } else if let explicitTunnel {
            effectiveMode = .egressTunnel
            effectiveTunnel = explicitTunnel
        } else if let inheritedMode = current?.networkMode {
            effectiveMode = inheritedMode
            effectiveTunnel = inheritedMode == .egressTunnel ? (current?.egressTunnel ?? .defaultDittoRelay) : current?.egressTunnel
        } else if let inheritedTunnel = current?.egressTunnel {
            effectiveMode = .egressTunnel
            effectiveTunnel = inheritedTunnel
        } else {
            effectiveMode = .egressTunnel
            effectiveTunnel = .defaultDittoRelay
        }

        let effectivePolicy = resolvedEgressPolicy()
        let policy = VMNetworkPolicy(
            mode: effectiveMode,
            egressTunnel: effectiveTunnel,
            egressPolicy: effectivePolicy
        )
        try policy.validate()
        return policy
    }

    struct SettingsSpec: Codable, Equatable {
        var isolation: String?
        var quietHours: QuietHoursSpec?
        var pauseOnBattery: Bool?
        var batteryThreshold: Int?

        enum CodingKeys: String, CodingKey {
            case isolation
            case quietHours = "quiet-hours"
            case pauseOnBattery = "pause-on-battery"
            case batteryThreshold = "battery-threshold"
        }
    }

    struct RunnerSpec: Codable, Equatable {
        var name: String
        var repo: String?
        var org: String?
        var labels: [String]?
        var isolation: String?
        var enableGUI: Bool?
        var openFiles: Int?
        var quietHours: QuietHoursSpec?
        var image: String?
        var count: Int?

        enum CodingKeys: String, CodingKey {
            case name, repo, org, labels, isolation, image, count
            case enableGUI = "enable-gui"
            case openFiles = "open-files"
            case quietHours = "quiet-hours"
        }
    }

    /// `never` (never pause) or a `{start, end}` window.
    enum QuietHoursSpec: Codable, Equatable {
        case never
        case window(start: String, end: String)

        private struct Window: Codable { var start: String; var end: String }

        init(from decoder: Decoder) throws {
            if let text = try? decoder.singleValueContainer().decode(String.self) {
                guard ["never", "off", "none"].contains(text.lowercased()) else {
                    throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "expected 'never' or {start, end}"))
                }
                self = .never
                return
            }
            let window = try Window(from: decoder)
            self = .window(start: window.start, end: window.end)
        }

        func encode(to encoder: Encoder) throws {
            switch self {
            case .never:
                var container = encoder.singleValueContainer()
                try container.encode("never")
            case .window(let start, let end):
                try Window(start: start, end: end).encode(to: encoder)
            }
        }

        init(_ quietHours: QuietHours) {
            self = quietHours.enabled ? .window(start: quietHours.start, end: quietHours.end) : .never
        }

        func resolved() throws -> QuietHours {
            switch self {
            case .never:
                return QuietHours(enabled: false, start: "00:00", end: "00:00")
            case .window(let start, let end):
                guard let start = QuietHours.normalizedTime(start), let end = QuietHours.normalizedTime(end) else {
                    throw DeclarativeConfigError.invalid("quiet-hours times must be HH:mm")
                }
                return QuietHours(enabled: true, start: start, end: end)
            }
        }
    }

    // MARK: - Files

    static let fileName = ".mac-runner.yml"

    /// `-f` path, else `./.mac-runner.yml`, else `~/.mac-runner/config.yml`.
    static func defaultPath(
        currentDirectory: String = FileManager.default.currentDirectoryPath,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let local = (currentDirectory as NSString).appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: local) { return local }
        return home.appendingPathComponent(".mac-runner/config.yml").path
    }

    static let supportedVersion = 1
    static let maxConfigBytes = 512 * 1024

    static func parse(_ text: String) throws -> DeclarativeConfig {
        guard text.utf8.count <= maxConfigBytes else {
            throw DeclarativeConfigError.invalid("config exceeds maximum allowed size (\(maxConfigBytes) bytes)")
        }
        // Reject YAML anchors/aliases (prevents billion-laughs exponential expansion DoS).
        if text.range(of: #"(?:^|[\s\[{,])([&*][A-Za-z0-9_-]+)"#, options: .regularExpression) != nil {
            throw DeclarativeConfigError.invalid("YAML anchors and aliases are not permitted in .mac-runner.yml")
        }
        do {
            try rejectUnknownKeys(in: text)
            let config = try YAMLDecoder().decode(DeclarativeConfig.self, from: text)
            if let version = config.version, version != supportedVersion {
                throw DeclarativeConfigError.invalid("version \(version) isn't supported (this Mac Runner reads version \(supportedVersion))")
            }
            if let teamID = config.resolvedExpectedTeamID() {
                let validTeamID = teamID.count == 10 &&
                    teamID.utf8.allSatisfy { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) }
                guard validTeamID else {
                    throw DeclarativeConfigError.invalid("expected_team_id must be a 10-character uppercase alphanumeric Apple Team ID")
                }
            }
            if config.compute != nil || config.egressTunnel != nil || config.egressPolicy != nil {
                if let maxSlots = config.compute?.maxVMSlots,
                   !(0...MacOSVMConstants.maxConcurrentMacOSVMs).contains(maxSlots) {
                    throw DeclarativeConfigError.invalid(
                        "compute.max-vm-slots must be between 0 and \(MacOSVMConstants.maxConcurrentMacOSVMs)"
                    )
                }
                _ = try config.resolvedVMNetworkPolicy()
            }
            return config
        } catch let error as DeclarativeConfigError {
            throw error
        } catch let error as DecodingError {
            throw DeclarativeConfigError.invalid(Self.describe(error))
        } catch {
            throw DeclarativeConfigError.invalid(error.localizedDescription)
        }
    }

    /// Unknown keys are errors, so a typo or a newer format can't silently
    /// read as "no runners" and prune everything.
    private static func rejectUnknownKeys(in text: String) throws {
        guard let root = try Yams.load(yaml: text) as? [String: Any] else { return }
        func check(_ dictionary: [String: Any], allowed: Set<String>, context: String) throws {
            if let unknown = dictionary.keys.filter({ !allowed.contains($0) }).sorted().first {
                throw DeclarativeConfigError.invalid("unknown key '\(unknown)'\(context)")
            }
        }
        try check(root, allowed: ["version", "settings", "runners", "compute", "egress_tunnel", "egress_policy", "security_tier", "expected_team_id"], context: "")
        if let settings = root["settings"] as? [String: Any] {
            try check(settings, allowed: ["isolation", "quiet-hours", "pause-on-battery", "battery-threshold"], context: " in settings")
        }
        if let compute = root["compute"] as? [String: Any] {
            try check(compute, allowed: ["operating-mode", "max-vm-slots", "network-mode", "egress_tunnel", "egress_policy", "security_tier", "expected_team_id"], context: " in compute")
            if let tunnel = compute["egress_tunnel"] as? [String: Any] {
                try check(tunnel, allowed: ["provider", "interface", "endpoint", "public-key", "allowed-ips", "dns", "mtu", "config-path"], context: " in compute.egress_tunnel")
            }
        }
        if let tunnel = root["egress_tunnel"] as? [String: Any] {
            try check(tunnel, allowed: ["provider", "interface", "endpoint", "public-key", "allowed-ips", "dns", "mtu", "config-path"], context: " in egress_tunnel")
        }
        for (index, runner) in ((root["runners"] as? [Any]) ?? []).enumerated() {
            guard let runner = runner as? [String: Any] else { continue }
            let name = (runner["name"] as? String).map { " '\($0)'" } ?? " #\(index + 1)"
            try check(runner, allowed: ["name", "repo", "org", "labels", "isolation", "enable-gui", "open-files", "quiet-hours", "image", "count"], context: " in runner\(name)")
        }
    }

    func yaml() throws -> String {
        try YAMLEncoder().encode(self)
    }

    private static func describe(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let context):
            return "missing '\(key.stringValue)' at \(path(context).isEmpty ? "top level" : path(context))"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            return "\(path(context)): \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }

    // MARK: - Resolution

    /// Runner specs expanded (`count`) and validated. `globalIsolation` is the
    /// global mode that will apply (for runners that don't set `isolation`).
    func desiredRunners(globalIsolation: IsolationMode = IsolationMode.none) throws -> [DesiredRunner] {
        var result: [DesiredRunner] = []
        for spec in runners {
            let name = spec.name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty,
                  name.count <= 64,
                  !name.contains(".."),
                  name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#, options: .regularExpression) != nil else {
                throw DeclarativeConfigError.invalid("runner name '\(spec.name)' may only contain letters, digits, '.', '_' and '-' (1-64 chars, starting with alphanumeric, no '..')")
            }
            let target: RunnerTarget
            switch (spec.repo, spec.org) {
            case let (repo?, nil):
                let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2,
                      parts.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
                      !repo.contains(".."),
                      repo.range(of: #"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
                    throw DeclarativeConfigError.invalid("\(name): repo must be owner/name (alphanumeric, '.', '_', '-')")
                }
                target = RunnerTarget(scope: .repo, identifier: repo)
            case let (nil, org?):
                guard !org.trimmingCharacters(in: .whitespaces).isEmpty,
                      !org.contains("/"),
                      !org.contains(".."),
                      org.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
                    throw DeclarativeConfigError.invalid("\(name): org must be an organization login (no slashes, alphanumeric/._-)")
                }
                target = RunnerTarget(scope: .org, identifier: org)
            default:
                throw DeclarativeConfigError.invalid("\(name): set exactly one of repo or org")
            }
            if let labels = spec.labels {
                for label in labels {
                    guard !label.isEmpty,
                          label.count <= 64,
                          label.range(of: #"^[A-Za-z0-9._:/-]+$"#, options: .regularExpression) != nil else {
                        throw DeclarativeConfigError.invalid("\(name): invalid runner label '\(label)'")
                    }
                }
            }
            if let image = spec.image {
                guard !image.isEmpty,
                      image.count <= 255,
                      image.range(of: #"^[A-Za-z0-9._:/@-]+$"#, options: .regularExpression) != nil else {
                    throw DeclarativeConfigError.invalid("\(name): invalid container image reference")
                }
            }
            let count = spec.count ?? 1
            guard (1...50).contains(count) else {
                throw DeclarativeConfigError.invalid("\(name): count must be between 1 and 50")
            }
            let isolation = try Self.isolation(spec.isolation, context: name)
            let effectiveIsolation = isolation ?? globalIsolation
            if spec.image != nil && effectiveIsolation != .container {
                throw DeclarativeConfigError.invalid("\(name): image requires container isolation")
            }
            if let openFiles = spec.openFiles, !(1...1_048_576).contains(openFiles) {
                throw DeclarativeConfigError.invalid("\(name): open-files must be between 1 and 1048576")
            }

            let desired = DesiredRunner(
                name: name,
                target: target,
                labels: spec.labels ?? Runner.defaultLabels(for: effectiveIsolation),
                isolation: isolation,
                enableGUI: spec.enableGUI ?? false,
                openFileLimit: spec.openFiles,
                quietHours: try spec.quietHours?.resolved(),
                containerImage: spec.image
            )
            if count == 1 {
                result.append(desired)
            } else {
                for index in 1...count {
                    var copy = desired
                    copy.name = "\(name)-\(index)"
                    result.append(copy)
                }
            }
        }

        var seen = Set<String>()
        for runner in result where !seen.insert(runner.name).inserted {
            throw DeclarativeConfigError.invalid("duplicate runner name '\(runner.name)'")
        }
        return result
    }

    /// nil = follow the global isolation mode.
    static func isolation(_ text: String?, context: String) throws -> IsolationMode? {
        switch text?.lowercased() {
        case nil, "global": return nil
        case "none": return IsolationMode.none
        case "user": return .dedicatedUser(username: IsolationMode.defaultUsername)
        case "container": return .container
        case let other?:
            throw DeclarativeConfigError.invalid("\(context): isolation '\(other)' must be none, user, container, or global")
        }
    }

    static func isolationName(_ mode: IsolationMode?) -> String? {
        switch mode {
        case nil: return nil
        case .none?: return "none"
        case .dedicatedUser?: return "user"
        case .container?: return "container"
        }
    }

    /// Settings with the file's overrides applied.
    func resolvedSettings(_ current: AppSettings) throws -> AppSettings {
        var result = current
        if let settings {
            if let isolation = settings.isolation {
                result.isolationMode = try Self.isolation(isolation, context: "settings") ?? IsolationMode.none
            }
            if let quietHours = settings.quietHours {
                let resolved = try quietHours.resolved()
                // Globally, "never" just means off; keep an existing off window's times.
                if resolved.enabled || current.quietHours?.enabled == true {
                    result.quietHours = resolved
                }
            }
            if let pauseOnBattery = settings.pauseOnBattery {
                result.pauseOnBattery = pauseOnBattery
            }
            if let threshold = settings.batteryThreshold {
                guard AppSettings.batteryPauseThresholdRange.contains(threshold) else {
                    throw DeclarativeConfigError.invalid("settings: battery-threshold must be 5-95")
                }
                result.batteryPauseThreshold = threshold
            }
        }
        if compute != nil || egressTunnel != nil {
            let resolvedPolicy = try resolvedVMNetworkPolicy(inheriting: current.compute)
            let maxSlots = compute?.maxVMSlots ?? current.compute?.maxVMSlots
            if let maxSlots, !(0...MacOSVMConstants.maxConcurrentMacOSVMs).contains(maxSlots) {
                throw DeclarativeConfigError.invalid(
                    "compute.max-vm-slots must be between 0 and \(MacOSVMConstants.maxConcurrentMacOSVMs)"
                )
            }
            result.compute = ComputeSettings(
                operatingMode: compute?.operatingMode ?? current.compute?.operatingMode,
                maxVMSlots: maxSlots,
                networkMode: resolvedPolicy.mode,
                egressTunnel: resolvedPolicy.egressTunnel
            )
        }
        return result
    }

    // MARK: - Export

    /// Describe the current setup as a config file.
    static func export(runners: [Runner], settings: AppSettings) -> DeclarativeConfig {
        let computeSpec: ComputeSpec? = settings.compute.map { compute in
            ComputeSpec(
                operatingMode: compute.operatingMode,
                maxVMSlots: compute.maxVMSlots,
                networkMode: compute.networkMode,
                egressTunnel: compute.egressTunnel
            )
        }
        return DeclarativeConfig(
            version: 1,
            settings: SettingsSpec(
                isolation: isolationName(settings.isolationMode) ?? "none",
                quietHours: settings.quietHours.map(QuietHoursSpec.init),
                pauseOnBattery: settings.pauseOnBattery,
                batteryThreshold: settings.batteryPauseThreshold
            ),
            runners: runners.sorted { $0.name < $1.name }.map { runner in
                RunnerSpec(
                    name: runner.name,
                    repo: runner.scope == .repo ? runner.repo : nil,
                    org: runner.scope == .org ? runner.repo : nil,
                    labels: runner.labels,
                    isolation: isolationName(runner.isolationMode),
                    enableGUI: runner.enableGUI ? true : nil,
                    openFiles: runner.openFileLimit,
                    quietHours: runner.quietHours.map(QuietHoursSpec.init),
                    image: runner.containerImage,
                    count: nil
                )
            },
            compute: computeSpec,
            egressTunnel: nil
        )
    }
}

enum DeclarativeConfigError: LocalizedError, Equatable {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return "Invalid config: \(message)"
        }
    }
}

enum ConfigApplyError: LocalizedError {
    case reregistrationFailed(name: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .reregistrationFailed(let name, let underlying):
            return "\(name) was removed but registering it again failed: \(underlying.localizedDescription). Run `mac-runner apply` again to retry."
        }
    }
}

/// One runner the config file asks for.
struct DesiredRunner: Equatable {
    var name: String
    var target: RunnerTarget
    var labels: [String]
    var isolation: IsolationMode?
    var enableGUI: Bool
    var openFileLimit: Int?
    var quietHours: QuietHours?
    var containerImage: String? = nil
}

/// What `mac-runner apply` will do.
enum ConfigChange: Equatable {
    case add(DesiredRunner)
    /// Registration details changed, so the runner must be removed and registered again.
    case recreate(Runner, DesiredRunner, reasons: [String])
    /// Changed in place; `restart` when a running runner must restart to pick it up.
    case update(Runner, DesiredRunner, changes: [String], restart: Bool)
    case remove(Runner)
    case settings(changes: [String])

    var isDestructive: Bool {
        switch self {
        case .recreate, .remove: return true
        default: return false
        }
    }

    var summary: String {
        switch self {
        case .add(let desired):
            return "+ add \(desired.name) (\(desired.target.displayName))"
        case .recreate(let runner, _, let reasons):
            return "± re-register \(runner.name): \(reasons.joined(separator: ", "))"
        case .update(let runner, _, let changes, let restart):
            return "~ update \(runner.name): \(changes.joined(separator: ", "))\(restart ? " (restarts)" : "")"
        case .remove(let runner):
            return "- remove \(runner.name) (\(runner.target.displayName))"
        case .settings(let changes):
            return "~ settings: \(changes.joined(separator: ", "))"
        }
    }
}

enum ConfigPlanner {
    /// Changes that turn `current` into what `desired` describes. Runners are
    /// matched by name; with `prune`, runners missing from the file are removed.
    static func plan(
        desired: [DesiredRunner],
        desiredSettings: AppSettings,
        current: [Runner],
        currentSettings: AppSettings,
        prune: Bool = true
    ) -> [ConfigChange] {
        var changes: [ConfigChange] = []

        let settingChanges = describeSettingChanges(from: currentSettings, to: desiredSettings)
        if !settingChanges.isEmpty {
            changes.append(.settings(changes: settingChanges))
        }

        for want in desired {
            guard let have = current.first(where: { $0.name == want.name }) else {
                changes.append(.add(want))
                continue
            }

            var reregister: [String] = []
            if have.target != want.target { reregister.append("target \(have.target.displayName) → \(want.target.displayName)") }
            if have.labels != want.labels { reregister.append("labels [\(have.labels.joined(separator: ", "))] → [\(want.labels.joined(separator: ", "))]") }
            // What matters is the isolation the runner actually uses: a change to
            // the global mode re-registers runners that inherit it.
            let haveIsolation = have.effectiveIsolationMode(global: currentSettings.isolationMode)
            let wantIsolation = want.isolation ?? desiredSettings.isolationMode
            if haveIsolation != wantIsolation {
                reregister.append("isolation \(DeclarativeConfig.isolationName(haveIsolation) ?? "none") → \(DeclarativeConfig.isolationName(wantIsolation) ?? "none")")
            }
            if !reregister.isEmpty {
                changes.append(.recreate(have, want, reasons: reregister))
                continue
            }

            var updates: [String] = []
            var restart = false
            if have.isolationMode != want.isolation {
                // Same effective isolation, only whether it's pinned or inherited changed.
                updates.append("isolation \(DeclarativeConfig.isolationName(have.isolationMode) ?? "global") → \(DeclarativeConfig.isolationName(want.isolation) ?? "global")")
            }
            if have.enableGUI != want.enableGUI {
                updates.append(want.enableGUI ? "enable GUI" : "disable GUI")
                restart = true
            }
            if have.containerImage != want.containerImage {
                updates.append("image \(have.containerImage ?? "default") → \(want.containerImage ?? "default")")
                restart = true
            }
            if have.openFileLimit != want.openFileLimit {
                updates.append("open-files \(have.openFileLimit.map(String.init) ?? "default") → \(want.openFileLimit.map(String.init) ?? "default")")
                restart = true
            }
            if !QuietHours.equivalent(have.quietHours, want.quietHours) {
                updates.append("quiet-hours \(describe(have.quietHours)) → \(describe(want.quietHours))")
            }
            if !updates.isEmpty {
                changes.append(.update(have, want, changes: updates, restart: restart && have.status == .running))
            }
        }

        if prune {
            let wanted = Set(desired.map(\.name))
            for have in current.sorted(by: { $0.name < $1.name }) where !wanted.contains(have.name) {
                changes.append(.remove(have))
            }
        }
        return changes
    }

    static func describe(_ quietHours: QuietHours?) -> String {
        guard let quietHours else { return "global" }
        return quietHours.enabled ? quietHours.displayRange : "never"
    }

    static func describeSettingChanges(from old: AppSettings, to new: AppSettings) -> [String] {
        var changes: [String] = []
        if old.isolationMode != new.isolationMode {
            changes.append("isolation → \(DeclarativeConfig.isolationName(new.isolationMode) ?? "none")")
        }
        if !QuietHours.equivalent(old.quietHours, new.quietHours) && (old.quietHours?.enabled ?? false || new.quietHours?.enabled ?? false) {
            changes.append("quiet-hours → \(new.quietHours.map { $0.enabled ? $0.displayRange : "off" } ?? "off")")
        }
        if old.pauseOnBattery != new.pauseOnBattery {
            changes.append("pause-on-battery → \(new.pauseOnBattery)")
        }
        if old.batteryPauseThreshold != new.batteryPauseThreshold {
            changes.append("battery-threshold → \(new.batteryPauseThreshold)%")
        }
        if old.compute != new.compute {
            changes.append("compute settings updated")
        }
        return changes
    }
}
