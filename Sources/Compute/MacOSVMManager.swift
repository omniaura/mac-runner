import Foundation

/// Persistent registry & lifecycle orchestrator for ephemeral macOS VMs.
///
/// Enforces:
/// - Explicit Apple Silicon 2-concurrent-macOS-VM hardware slot limit
/// - Strict multi-tenant security defaults (zero host folder mounts, network isolation)
/// - Ephemeral APFS CoW disk cloning on create and guaranteed wipe on destroy
/// - Host-safe `pf` network isolation rules applied on start and removed on stop/destroy
actor MacOSVMManager {
    private let driver: any MacOSVMDriver
    private let cloneManager: APFSCloneManager
    private let networkIsolation: NetworkIsolationService
    private let registryURL: URL
    private let maxConcurrentVMs: Int
    private let applyNetworkRulesDryRun: Bool
    private let hostPhysicalCPUs: Int
    private let hostMemoryBytes: UInt64

    private var instances: [UUID: VMInstance] = [:]

    init(
        driver: any MacOSVMDriver = VirtualizationFrameworkVMDriver(),
        cloneManager: APFSCloneManager = APFSCloneManager(),
        networkIsolation: NetworkIsolationService = NetworkIsolationService(),
        registryURL: URL? = nil,
        maxConcurrentVMs: Int = MacOSVMConstants.maxConcurrentMacOSVMs,
        applyNetworkRulesDryRun: Bool = false,
        hostPhysicalCPUs: Int = ProcessInfo.processInfo.processorCount,
        hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        self.driver = driver
        self.cloneManager = cloneManager
        self.networkIsolation = networkIsolation
        self.registryURL = registryURL ?? cloneManager.rootDirectory.appendingPathComponent("registry.json")
        self.maxConcurrentVMs = min(max(1, maxConcurrentVMs), MacOSVMConstants.maxConcurrentMacOSVMs)
        self.applyNetworkRulesDryRun = applyNetworkRulesDryRun
        self.hostPhysicalCPUs = hostPhysicalCPUs
        self.hostMemoryBytes = hostMemoryBytes
        self.instances = Self.loadRegistry(from: self.registryURL)
    }

    // MARK: - Queries

    func listVMs() -> [VMInstance] {
        instances.values.sorted { $0.createdAt < $1.createdAt }
    }

    func vm(namedOrID identifier: String) -> VMInstance? {
        if let uuid = UUID(uuidString: identifier), let found = instances[uuid] {
            return found
        }
        return instances.values.first { $0.name == identifier }
    }

    func vm(id: UUID) -> VMInstance? {
        instances[id]
    }

    func activeSlotCount() -> Int {
        instances.values.filter { $0.state.occupiesHardwareSlot }.count
    }

    func availableSlotCount() -> Int {
        max(0, maxConcurrentVMs - activeSlotCount())
    }

    func slotSummary() -> VMSlotSummary {
        let active = instances.values.filter { $0.state.occupiesHardwareSlot }
        return VMSlotSummary(
            activeSlots: active.count,
            maxSlots: maxConcurrentVMs,
            totalVMs: instances.count,
            runningVMNames: active.map(\.name).sorted()
        )
    }

    func metrics(for id: UUID) async -> VMResourceMetrics? {
        await driver.metrics(for: id)
    }

    // MARK: - Lifecycle

    /// Provisions a new ephemeral macOS VM by validating its profile and creating
    /// an APFS clone-on-write snapshot of its base disk image.
    @discardableResult
    func createVM(
        profile: VMProfile,
        leaseID: UUID? = nil,
        forceFallbackCopy: Bool = false
    ) throws -> VMInstance {
        try profile.validate(hostPhysicalCPUs: hostPhysicalCPUs, hostMemoryBytes: hostMemoryBytes)

        if instances.values.contains(where: { $0.name == profile.name && $0.state != .destroyed }) {
            throw MacOSVMError.duplicateVMName(profile.name)
        }

        let vmID = UUID()
        let baseImageURL = URL(fileURLWithPath: profile.baseImagePath)
        let auxURL = profile.auxiliaryStorageTemplatePath.map { URL(fileURLWithPath: $0) }

        let snapshot = try cloneManager.createEphemeralSnapshot(
            vmID: vmID,
            baseImageURL: baseImageURL,
            auxiliaryStorageTemplateURL: auxURL,
            forceFallbackCopy: forceFallbackCopy
        )

        let instance = VMInstance(
            id: vmID,
            name: profile.name,
            profile: profile,
            state: .created,
            workspaceDirectory: snapshot.workspaceDirectory.path,
            ephemeralDiskPath: snapshot.diskImageURL.path,
            auxiliaryStoragePath: snapshot.auxiliaryStorageURL?.path,
            cloneMethod: snapshot.cloneMethod,
            createdAt: Date(),
            leaseID: leaseID
        )

        instances[vmID] = instance
        try persistRegistry()
        return instance
    }

    /// Starts a created or stopped macOS VM, enforcing the 2-concurrent-macOS-VM hardware cap
    /// and applying host-safe network isolation rules before boot.
    @discardableResult
    func startVM(namedOrID identifier: String) async throws -> VMInstance {
        guard var instance = vm(namedOrID: identifier) else {
            throw MacOSVMError.vmNotFound(identifier)
        }
        guard instance.state == .created || instance.state == .stopped || instance.state == .failed else {
            throw MacOSVMError.invalidStateTransition(name: instance.name, from: instance.state, action: "start")
        }

        let active = activeSlotCount()
        guard active < maxConcurrentVMs else {
            throw MacOSVMError.slotLimitReached(active: active, limit: maxConcurrentVMs)
        }

        try instance.profile.validate(hostPhysicalCPUs: hostPhysicalCPUs, hostMemoryBytes: hostMemoryBytes)

        instance.state = .starting
        instance.lastError = nil
        instances[instance.id] = instance
        try persistRegistry()

        do {
            try await networkIsolation.applyPolicy(
                instance.profile.securityPolicy.networkPolicy,
                for: instance.id,
                dryRun: applyNetworkRulesDryRun
            )
            try await driver.startVM(instance)
            instance.state = .running
            instance.startedAt = Date()
            instance.stoppedAt = nil
            instances[instance.id] = instance
            try persistRegistry()
            return instance
        } catch {
            try? await networkIsolation.removePolicy(for: instance.id, dryRun: applyNetworkRulesDryRun)
            instance.state = .failed
            instance.lastError = error.localizedDescription
            instances[instance.id] = instance
            try? persistRegistry()
            throw error
        }
    }

    /// Stops a running VM cleanly (or force-kills it) and removes its `pf` network rules.
    @discardableResult
    func stopVM(
        namedOrID identifier: String,
        force: Bool = false,
        gracefulTimeout: TimeInterval = MacOSVMConstants.defaultGracefulShutdownTimeoutSeconds
    ) async throws -> VMInstance {
        guard var instance = vm(namedOrID: identifier) else {
            throw MacOSVMError.vmNotFound(identifier)
        }
        guard instance.state == .running || instance.state == .starting else {
            if instance.state == .stopped || instance.state == .created {
                return instance
            }
            throw MacOSVMError.invalidStateTransition(name: instance.name, from: instance.state, action: "stop")
        }

        instance.state = .stopping
        instances[instance.id] = instance
        try persistRegistry()

        defer {
            Task { [networkIsolation, id = instance.id, dryRun = applyNetworkRulesDryRun] in
                try? await networkIsolation.removePolicy(for: id, dryRun: dryRun)
            }
        }

        try await driver.stopVM(id: instance.id, force: force, gracefulTimeout: gracefulTimeout)
        try? await networkIsolation.removePolicy(for: instance.id, dryRun: applyNetworkRulesDryRun)

        instance.state = .stopped
        instance.stoppedAt = Date()
        instances[instance.id] = instance
        try persistRegistry()
        return instance
    }

    /// Stops (if running), wipes the ephemeral APFS clone workspace, and removes the VM from registry.
    func destroyVM(namedOrID identifier: String, force: Bool = true) async throws {
        guard let instance = vm(namedOrID: identifier) else {
            throw MacOSVMError.vmNotFound(identifier)
        }

        if instance.state.occupiesHardwareSlot {
            _ = try await stopVM(namedOrID: instance.id.uuidString, force: force)
        } else {
            try? await networkIsolation.removePolicy(for: instance.id, dryRun: applyNetworkRulesDryRun)
        }

        if instance.profile.securityPolicy.wipeEphemeralDiskOnTeardown {
            try cloneManager.wipeEphemeralWorkspace(for: instance.id)
        }

        instances.removeValue(forKey: instance.id)
        try persistRegistry()
    }

    /// Sweeps any orphaned VM directories left behind by crashes.
    @discardableResult
    func sweepOrphanedWorkspaces() throws -> [URL] {
        try cloneManager.sweepOrphanedWorkspaces(keeping: Set(instances.keys))
    }

    // MARK: - Persistence

    private func persistRegistry() throws {
        let dir = registryURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(Array(instances.values))
        try data.write(to: registryURL, options: .atomic)
    }

    private static func loadRegistry(from url: URL) -> [UUID: VMInstance] {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return [:]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let list = try? decoder.decode([VMInstance].self, from: data) else {
            return [:]
        }
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    /// Lightweight synchronous snapshot of persisted VM slots for menu-bar status display.
    nonisolated static func readPersistedSlotSummary(
        registryURL: URL = APFSCloneManager.defaultRootDirectory().appendingPathComponent("registry.json"),
        maxSlots: Int = MacOSVMConstants.maxConcurrentMacOSVMs
    ) -> VMSlotSummary {
        let loaded = loadRegistry(from: registryURL)
        let active = loaded.values.filter { $0.state.occupiesHardwareSlot }
        return VMSlotSummary(
            activeSlots: active.count,
            maxSlots: maxSlots,
            totalVMs: loaded.count,
            runningVMNames: active.map(\.name).sorted()
        )
    }
}
