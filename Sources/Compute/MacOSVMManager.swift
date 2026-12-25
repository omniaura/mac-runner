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
    private var maxConcurrentVMs: Int
    private let applyNetworkRulesDryRun: Bool
    let hostPhysicalCPUs: Int
    let hostMemoryBytes: UInt64
    let maxDiskBytesPerVM: UInt64

    private var instances: [UUID: VMInstance] = [:]
    /// While the registry cannot be read, the number of running VMs is unknown, so slot queries
    /// report none available.
    private var isRegistryReadable: Bool
    /// Monotonic per-VM lifecycle epoch to prevent stale async stop/start completions from clobbering newer transitions.
    private var lifecycleEpoch: [UUID: UInt64] = [:]

    init(
        driver: any MacOSVMDriver = VirtualizationFrameworkVMDriver(),
        cloneManager: APFSCloneManager = APFSCloneManager(),
        networkIsolation: NetworkIsolationService = NetworkIsolationService(),
        registryURL: URL? = nil,
        maxConcurrentVMs: Int = MacOSVMConstants.maxConcurrentMacOSVMs,
        applyNetworkRulesDryRun: Bool = false,
        hostPhysicalCPUs: Int = ProcessInfo.processInfo.processorCount,
        hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        maxDiskBytesPerVM: UInt64 = HostGuardrailPolicy.defaultMaxDiskBytesPerVM
    ) {
        self.driver = driver
        self.cloneManager = cloneManager
        self.networkIsolation = networkIsolation
        self.registryURL = registryURL ?? cloneManager.rootDirectory.appendingPathComponent("registry.json")
        self.maxConcurrentVMs = min(max(0, maxConcurrentVMs), MacOSVMConstants.maxConcurrentMacOSVMs)
        self.applyNetworkRulesDryRun = applyNetworkRulesDryRun
        self.hostPhysicalCPUs = hostPhysicalCPUs
        self.hostMemoryBytes = hostMemoryBytes
        self.maxDiskBytesPerVM = max(1, maxDiskBytesPerVM)
        let loaded = try? Self.loadRegistry(from: self.registryURL)
        self.instances = loaded ?? [:]
        self.isRegistryReadable = loaded != nil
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
        guard hasReadableRegistry() else { return maxConcurrentVMs }
        return instances.values.filter { $0.state.occupiesHardwareSlot }.count
    }

    /// Retries an unreadable registry, so slots come back once the file is repaired.
    private func hasReadableRegistry() -> Bool {
        if !isRegistryReadable { try? synchronizeWithRegistry() }
        return isRegistryReadable
    }

    func availableSlotCount() -> Int {
        max(0, maxConcurrentVMs - activeSlotCount())
    }

    func slotSummary() -> VMSlotSummary {
        let activeSlots = activeSlotCount()
        let active = instances.values.filter { $0.state.occupiesHardwareSlot }
        return VMSlotSummary(
            activeSlots: activeSlots,
            maxSlots: maxConcurrentVMs,
            totalVMs: instances.count,
            runningVMNames: active.map(\.name).sorted()
        )
    }

    func setMaxConcurrentVMs(_ limit: Int) {
        maxConcurrentVMs = min(max(0, limit), MacOSVMConstants.maxConcurrentMacOSVMs)
    }

    func metrics(for id: UUID) async -> VMResourceMetrics? {
        await driver.metrics(for: id)
    }

    /// Returns total allocated vCPUs and RAM bytes across all currently active hardware-slot VMs.
    func activeAllocatedResources() -> (vcpus: Int, memoryBytes: UInt64) {
        var vcpus = 0
        var mem: UInt64 = 0
        for vm in instances.values where vm.state.occupiesHardwareSlot {
            vcpus += vm.profile.quota.vcpus
            mem = mem &+ vm.profile.quota.memoryBytes
        }
        return (vcpus, mem)
    }

    /// Returns a single consistent snapshot of hardware slot cap and every active VM's
    /// lease ID and resource quota, allowing callers like `LeaseManager` to reconcile
    /// in-flight reservations without double-counting VMs already in `.starting`.
    func activeSlotOccupancy() -> (maxSlots: Int, slots: [(leaseID: UUID?, vcpus: Int, memoryBytes: UInt64)]) {
        guard hasReadableRegistry() else {
            return (maxConcurrentVMs, Array(repeating: (leaseID: nil, vcpus: 0, memoryBytes: 0), count: maxConcurrentVMs))
        }
        let occupied = instances.values
            .filter { $0.state.occupiesHardwareSlot }
            .map { (leaseID: $0.leaseID, vcpus: $0.profile.quota.vcpus, memoryBytes: $0.profile.quota.memoryBytes) }
        return (maxConcurrentVMs, occupied)
    }

    /// Returns live APFS workspace disk usage in bytes for `id`.
    func workspaceDiskUsageBytes(for id: UUID) -> UInt64 {
        cloneManager.workspaceDiskUsageBytes(for: id)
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
        try synchronizeWithRegistry()

        if instances.values.contains(where: { $0.name == profile.name && $0.state != .destroyed }) {
            throw MacOSVMError.duplicateVMName(profile.name)
        }

        let vmID = UUID()
        let baseImageURL = URL(fileURLWithPath: profile.baseImagePath)
        let auxURL = profile.auxiliaryStorageTemplatePath.map { URL(fileURLWithPath: $0) }
        let effectiveDiskCap = min(profile.quota.diskBytes, maxDiskBytesPerVM)

        let snapshot = try cloneManager.createEphemeralSnapshot(
            vmID: vmID,
            baseImageURL: baseImageURL,
            auxiliaryStorageTemplateURL: auxURL,
            forceFallbackCopy: forceFallbackCopy,
            maxDiskBytes: effectiveDiskCap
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

        do {
            try persistRegistry(upserting: instance)
        } catch {
            try? cloneManager.wipeEphemeralWorkspace(for: vmID, secureWipe: false)
            throw error
        }
        return instance
    }

    /// Starts a created or stopped macOS VM, enforcing the 2-concurrent-macOS-VM hardware cap
    /// and applying host-safe network isolation rules before boot.
    @discardableResult
    func startVM(namedOrID identifier: String) async throws -> VMInstance {
        try synchronizeWithRegistry()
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

        let previousState = instance.state
        let previousOwnerPID = instance.ownerPID
        let epoch = bumpEpoch(for: instance.id)

        instance.state = .starting
        instance.ownerPID = getpid()
        instance.lastError = nil
        instances[instance.id] = instance

        do {
            // Atomically verify & persist the .starting slot reservation under flock(LOCK_EX)
            // so concurrent tasks AND concurrent processes can never exceed maxConcurrentVMs.
            try withLockedRegistry { registry in
                try Self.reserveStart(of: instance, in: &registry, limit: maxConcurrentVMs)
            }
        } catch {
            // Roll back our .starting reservation, unless the locked registry already replaced it
            // with another process's authoritative record.
            if var current = instances[instance.id], current.state == .starting, current.ownerPID == getpid() {
                current.state = previousState
                current.ownerPID = previousOwnerPID
                current.lastError = error.localizedDescription
                instances[instance.id] = current
            }
            throw error
        }

        var policyApplied = false
        var driverStarted = false

        do {
            try await networkIsolation.applyPolicy(
                instance.profile.securityPolicy.networkPolicy,
                for: instance.id,
                dryRun: applyNetworkRulesDryRun
            )
            policyApplied = true

            // Re-check actor state & epoch after suspension to guard against concurrent mutation.
            guard lifecycleEpoch[instance.id] == epoch,
                  let currentAfterPolicy = instances[instance.id],
                  currentAfterPolicy.state == .starting else {
                try? await networkIsolation.removePolicy(for: instance.id, dryRun: applyNetworkRulesDryRun)
                throw MacOSVMError.invalidStateTransition(
                    name: instance.name,
                    from: instances[instance.id]?.state ?? .destroyed,
                    action: "start"
                )
            }

            try await driver.startVM(instance)
            driverStarted = true

            // Re-check actor state & epoch after driver boot suspension.
            guard lifecycleEpoch[instance.id] == epoch,
                  var currentAfterBoot = instances[instance.id],
                  currentAfterBoot.state == .starting else {
                try? await driver.stopVM(id: instance.id, force: true, gracefulTimeout: 5)
                try? await networkIsolation.removePolicy(for: instance.id, dryRun: applyNetworkRulesDryRun)
                throw MacOSVMError.invalidStateTransition(
                    name: instance.name,
                    from: instances[instance.id]?.state ?? .destroyed,
                    action: "start"
                )
            }

            currentAfterBoot.state = .running
            currentAfterBoot.ownerPID = getpid()
            currentAfterBoot.startedAt = Date()
            currentAfterBoot.stoppedAt = nil
            currentAfterBoot.lastError = nil
            instances[instance.id] = currentAfterBoot

            do {
                try persistRegistry(upserting: currentAfterBoot)
                return currentAfterBoot
            } catch let persistError {
                // Guest is already running: attempt clean rollback before releasing slot/policy.
                do {
                    try await driver.stopVM(id: instance.id, force: true, gracefulTimeout: 5)
                    try? await networkIsolation.removePolicy(for: instance.id, dryRun: applyNetworkRulesDryRun)
                    currentAfterBoot.state = .failed
                    currentAfterBoot.ownerPID = nil
                    currentAfterBoot.lastError = persistError.localizedDescription
                    instances[instance.id] = currentAfterBoot
                    try? persistRegistry(upserting: currentAfterBoot)
                } catch let rollbackError {
                    // Shutdown failed: retain isolation and slot accounting so caller can retry stop.
                    currentAfterBoot.state = .stopping
                    currentAfterBoot.lastError = "Registry save failed (\(persistError.localizedDescription)) and rollback stop failed (\(rollbackError.localizedDescription))"
                    instances[instance.id] = currentAfterBoot
                }
                throw persistError
            }
        } catch {
            if !driverStarted {
                if policyApplied && lifecycleEpoch[instance.id] == epoch {
                    try? await networkIsolation.removePolicy(for: instance.id, dryRun: applyNetworkRulesDryRun)
                }
                if lifecycleEpoch[instance.id] == epoch,
                   var latest = instances[instance.id],
                   latest.state == .starting {
                    latest.state = .failed
                    latest.ownerPID = nil
                    latest.lastError = error.localizedDescription
                    instances[instance.id] = latest
                    try? persistRegistry(upserting: latest)
                }
            }
            throw error
        }
    }

    /// Stops a running (or retryable stopping) VM cleanly or via force-kill,
    /// removing its `pf` network rules only after shutdown succeeds and epoch still matches.
    @discardableResult
    func stopVM(
        namedOrID identifier: String,
        force: Bool = false,
        gracefulTimeout: TimeInterval = MacOSVMConstants.defaultGracefulShutdownTimeoutSeconds
    ) async throws -> VMInstance {
        try synchronizeWithRegistry()
        guard var instance = vm(namedOrID: identifier) else {
            throw MacOSVMError.vmNotFound(identifier)
        }
        guard instance.state != .starting else {
            throw MacOSVMError.invalidStateTransition(name: instance.name, from: .starting, action: "stop")
        }
        guard instance.state == .running || instance.state == .stopping else {
            if instance.state == .stopped || instance.state == .created {
                return instance
            }
            throw MacOSVMError.invalidStateTransition(name: instance.name, from: instance.state, action: "stop")
        }

        try ensureNotOwnedByOtherLiveProcess(instance)

        let epoch = bumpEpoch(for: instance.id)
        instance.state = .stopping
        instances[instance.id] = instance
        try persistRegistry(upserting: instance)

        do {
            try await driver.stopVM(id: instance.id, force: force, gracefulTimeout: gracefulTimeout)
        } catch {
            if lifecycleEpoch[instance.id] == epoch, var current = instances[instance.id] {
                // Preserve isolation policy and `.stopping` slot accounting so stop/destroy can be retried.
                current.lastError = error.localizedDescription
                instances[instance.id] = current
                try? persistRegistry(upserting: current)
            }
            throw error
        }

        // Guard against a concurrent start taking over while driver.stopVM was suspended.
        guard lifecycleEpoch[instance.id] == epoch,
              var current = instances[instance.id],
              current.state == .stopping else {
            throw MacOSVMError.invalidStateTransition(
                name: instance.name,
                from: instances[instance.id]?.state ?? .destroyed,
                action: "stop"
            )
        }

        try await networkIsolation.removePolicy(for: instance.id, dryRun: applyNetworkRulesDryRun)

        current.state = .stopped
        current.ownerPID = nil
        current.stoppedAt = Date()
        current.lastError = nil
        instances[instance.id] = current
        try persistRegistry(upserting: current)
        return current
    }

    /// Checks whether the native driver still reports `id` as running; if the guest exited
    /// on its own, cleans up its `pf` policy and reconciles the registry to `.stopped`.
    @discardableResult
    func reconcileRunningState(for id: UUID) async -> VMInstance? {
        guard (try? synchronizeWithRegistry()) != nil,
              var current = instances[id],
              current.state == .running,
              (try? ensureNotOwnedByOtherLiveProcess(current)) != nil else {
            return instances[id]
        }
        let epoch = lifecycleEpoch[id]
        let stillRunning = await driver.isRunning(id: id)
        if stillRunning {
            return current
        }
        guard lifecycleEpoch[id] == epoch, instances[id]?.state == .running else {
            return instances[id]
        }
        try? await networkIsolation.removePolicy(for: id, dryRun: applyNetworkRulesDryRun)
        guard lifecycleEpoch[id] == epoch, instances[id]?.state == .running else {
            return instances[id]
        }
        current.state = .stopped
        current.ownerPID = nil
        current.stoppedAt = Date()
        instances[id] = current
        try? persistRegistry(upserting: current)
        return current
    }

    /// Stops (if running), wipes the ephemeral APFS clone workspace, and removes the VM from registry.
    func destroyVM(namedOrID identifier: String, force: Bool = true) async throws {
        let cached = vm(namedOrID: identifier)
        try synchronizeWithRegistry()
        guard let instance = vm(namedOrID: cached?.id.uuidString ?? identifier) else {
            throw MacOSVMError.vmNotFound(identifier)
        }
        guard instance.state != .starting else {
            throw MacOSVMError.invalidStateTransition(name: instance.name, from: .starting, action: "destroy")
        }
        try ensureNotOwnedByOtherLiveProcess(instance)
        // Another manager started this VM since we last looked: the caller decided on stale state.
        // With no earlier record, a slot held by this very process belongs to another manager in it.
        let expectedLive = cached?.state.occupiesHardwareSlot ?? (instance.ownerPID != getpid())
        guard expectedLive || !instance.state.occupiesHardwareSlot else {
            throw MacOSVMError.invalidStateTransition(name: instance.name, from: instance.state, action: "destroy")
        }

        if instance.state.occupiesHardwareSlot {
            _ = try await stopVM(namedOrID: instance.id.uuidString, force: force)
        }

        // Claim the VM as `.stopping` before suspending again, so neither a concurrent task nor
        // another process can start it while its pf rules and disk are being removed.
        let epoch = bumpEpoch(for: instance.id)
        let claimed = try withLockedRegistry { registry in
            guard var record = registry[instance.id] else {
                throw MacOSVMError.vmNotFound(identifier)
            }
            guard !record.state.occupiesHardwareSlot else {
                throw MacOSVMError.invalidStateTransition(name: record.name, from: record.state, action: "destroy")
            }
            record.state = .stopping
            record.ownerPID = getpid()
            registry[record.id] = record
            return record
        }

        do {
            try await networkIsolation.removePolicy(for: claimed.id, dryRun: applyNetworkRulesDryRun)
            guard lifecycleEpoch[claimed.id] == epoch else {
                throw MacOSVMError.invalidStateTransition(
                    name: claimed.name,
                    from: instances[claimed.id]?.state ?? .destroyed,
                    action: "destroy"
                )
            }
            if claimed.profile.securityPolicy.wipeEphemeralDiskOnTeardown {
                try cloneManager.wipeEphemeralWorkspace(
                    for: claimed.id,
                    secureWipe: claimed.profile.securityPolicy.secureWipeOnTeardown
                )
            }
        } catch {
            // Release the claim (the guest is already down) so destroy can be retried.
            if lifecycleEpoch[claimed.id] == epoch {
                var failed = claimed
                failed.state = .failed
                failed.ownerPID = nil
                failed.lastError = error.localizedDescription
                try? persistRegistry(upserting: failed)
            }
            throw error
        }

        try withLockedRegistry { registry in
            registry[claimed.id] = nil
        }
    }

    /// Refreshes `instances` from the locked registry so decisions never rest on stale records.
    private func synchronizeWithRegistry() throws {
        try withLockedRegistry { _ in }
    }

    /// Admits `candidate` into the authoritative registry as `.starting`, or throws.
    private static func reserveStart(
        of candidate: VMInstance,
        in registry: inout [UUID: VMInstance],
        limit: Int
    ) throws {
        guard let record = registry[candidate.id] else {
            throw MacOSVMError.vmNotFound(candidate.id.uuidString)
        }
        guard !record.state.occupiesHardwareSlot else {
            if let ownerPID = record.ownerPID, ownerPID != getpid(), isProcessAlive(ownerPID) {
                throw MacOSVMError.foreignProcessOwner(name: record.name, ownerPID: ownerPID)
            }
            throw MacOSVMError.invalidStateTransition(name: record.name, from: record.state, action: "start")
        }
        let active = registry.values.filter { $0.state.occupiesHardwareSlot }.count
        guard active < limit else {
            throw MacOSVMError.slotLimitReached(active: active, limit: limit)
        }
        registry[candidate.id] = candidate
    }

    private func bumpEpoch(for id: UUID) -> UInt64 {
        let next = (lifecycleEpoch[id] ?? 0) &+ 1
        lifecycleEpoch[id] = next
        return next
    }

    private func ensureNotOwnedByOtherLiveProcess(_ instance: VMInstance) throws {
        guard instance.state.occupiesHardwareSlot,
              let ownerPID = instance.ownerPID,
              ownerPID != getpid(),
              Self.isProcessAlive(ownerPID) else {
            return
        }
        throw MacOSVMError.foreignProcessOwner(name: instance.name, ownerPID: ownerPID)
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Sweeps any orphaned VM directories left behind by crashes.
    @discardableResult
    func sweepOrphanedWorkspaces() throws -> [URL] {
        try withLockedRegistry { registry in
            try cloneManager.sweepOrphanedWorkspaces(keeping: Set(registry.keys))
        }
    }

    // MARK: - Persistence

    private func persistRegistry(upserting instance: VMInstance) throws {
        try withLockedRegistry { registry in
            registry[instance.id] = instance
        }
    }

    /// Runs `body` on the authoritative registry under an exclusive cross-process lock, then saves
    /// any change. If `body` throws, nothing is saved. Either way `instances` ends up matching the
    /// registry on disk, so CLI and GUI managers never act on each other's stale records.
    /// Enforces `0o700` directory and `0o600` file permissions.
    private func withLockedRegistry<T>(_ body: (inout [UUID: VMInstance]) throws -> T) throws -> T {
        let dir = registryURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let lockPath = dir.appendingPathComponent("registry.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw MacOSVMError.driverError("Failed to open VM registry lock file at '\(lockPath)'")
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        guard flock(fd, LOCK_EX) == 0 else {
            throw MacOSVMError.driverError("Failed to acquire VM registry lock at '\(lockPath)'")
        }

        isRegistryReadable = false
        let stored = try Self.loadRegistry(from: registryURL)
        isRegistryReadable = true
        var registry = stored
        // For a VM this process is running, memory can be ahead of a save that failed.
        for local in instances.values where local.ownerPID == getpid() && local.state.occupiesHardwareSlot {
            if stored[local.id]?.ownerPID == getpid() { registry[local.id] = local }
        }
        let current = registry
        let result: T
        do {
            result = try body(&registry)
        } catch {
            instances = current
            throw error
        }
        if registry != stored {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try Self.writePrivateFileAtomically(encoder.encode(Array(registry.values)), to: registryURL)
        }
        instances = registry
        return result
    }

    private static func writePrivateFileAtomically(_ data: Data, to destination: URL) throws {
        let tmpURL = destination
            .deletingLastPathComponent()
            .appendingPathComponent(".registry.\(UUID().uuidString).tmp")
        let fd = Darwin.open(tmpURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw MacOSVMError.driverError("Failed to create temp registry file (errno \(errno))")
        }
        var closed = false
        defer { if !closed { Darwin.close(fd) } }

        let ok: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                written += n
            }
            return true
        }
        guard ok else {
            Darwin.close(fd)
            closed = true
            _ = Darwin.unlink(tmpURL.path)
            throw MacOSVMError.driverError("Failed writing VM registry file")
        }
        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        closed = true
        guard Darwin.rename(tmpURL.path, destination.path) == 0 else {
            let code = errno
            _ = Darwin.unlink(tmpURL.path)
            throw MacOSVMError.driverError("Failed to commit VM registry file (errno \(code))")
        }
    }

    /// Only a missing file counts as an empty registry. Treating an unreadable one as empty would
    /// forget running VMs and hand out their slots again.
    private static func loadRegistry(from url: URL) throws -> [UUID: VMInstance] {
        var info = stat()
        if lstat(url.path, &info) != 0, errno == ENOENT {
            return [:]
        }
        do {
            let data = try HostSecurityVerifier.readRegularFileSafely(atPath: url.path, maxBytes: 4 * 1024 * 1024)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let records = try decoder.decode([VMInstance].self, from: data)
            return Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        } catch {
            throw MacOSVMError.driverError(
                "VM registry '\(url.path)' is unreadable (\(error.localizedDescription)). Stop any running VMs, then move the file aside."
            )
        }
    }

    /// Lightweight synchronous snapshot of persisted VM slots for menu-bar status display.
    nonisolated static func readPersistedSlotSummary(
        registryURL: URL = APFSCloneManager.defaultRootDirectory().appendingPathComponent("registry.json"),
        maxSlots: Int = MacOSVMConstants.maxConcurrentMacOSVMs
    ) -> VMSlotSummary {
        guard let loaded = try? loadRegistry(from: registryURL) else {
            // Unknown must not look free, so report every slot as taken.
            return VMSlotSummary(activeSlots: maxSlots, maxSlots: maxSlots, totalVMs: maxSlots, runningVMNames: [])
        }
        let active = loaded.values.filter { $0.state.occupiesHardwareSlot }
        return VMSlotSummary(
            activeSlots: active.count,
            maxSlots: maxSlots,
            totalVMs: loaded.count,
            runningVMNames: active.map(\.name).sorted()
        )
    }
}
