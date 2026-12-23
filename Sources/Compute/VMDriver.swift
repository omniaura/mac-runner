import Darwin
import Foundation
#if canImport(Virtualization)
@preconcurrency import Virtualization
#endif

/// Inspectable summary of attached virtual hardware surfaces for a `VMProfile`,
/// allowing deterministic verification of Tier 2 lockdown guarantees even in CI
/// environments without Virtualization.framework entitlements.
struct VMDeviceLockdownPlan: Sendable, Equatable {
    var attachesHostDirectorySharing: Bool
    var attachesClipboardConsole: Bool
    var attachesSerialConsole: Bool
    var attachesGraphicsFramebuffer: Bool
    var attachesHIDInput: Bool
    var attachesUSBKeyboard: Bool
    var attachesPointingDevice: Bool
    var attachesAudioOrCamera: Bool
    var attachesUSBControllers: Bool
    var attachesMemoryBalloon: Bool
    var attachesNetworkInterface: Bool
    var networkAttachment: VMNetworkAttachmentKind

    var usesUserspaceNetworkBridge: Bool {
        networkAttachment == .userspaceFileHandle
    }

    var usesHostNAT: Bool {
        networkAttachment == .hostNAT
    }

    var isTier2LockedDown: Bool {
        !attachesHostDirectorySharing &&
            !attachesClipboardConsole &&
            !attachesSerialConsole &&
            !attachesGraphicsFramebuffer &&
            !attachesHIDInput &&
            !attachesUSBKeyboard &&
            !attachesPointingDevice &&
            !attachesAudioOrCamera &&
            !attachesUSBControllers &&
            !attachesMemoryBalloon &&
            !usesHostNAT
    }

    /// True when the VM attaches full interactive macOS desktop hardware
    /// (`VZMacGraphicsDeviceConfiguration` + `VZUSBKeyboardConfiguration` + pointing device)
    /// while preserving zero host mounts, zero clipboard, zero serial ports, and zero host NAT.
    var isOwnerInteractiveDesktopReady: Bool {
        attachesGraphicsFramebuffer &&
            attachesHIDInput &&
            attachesUSBKeyboard &&
            attachesPointingDevice &&
            !attachesHostDirectorySharing &&
            !attachesClipboardConsole &&
            !attachesSerialConsole &&
            !attachesAudioOrCamera &&
            !attachesUSBControllers &&
            !attachesMemoryBalloon &&
            !usesHostNAT
    }

    static func plan(for profile: VMProfile) -> VMDeviceLockdownPlan {
        let interactiveDesktop = profile.securityPolicy.allowInteractiveDesktop &&
            profile.securityPolicy.allowHostFramebufferCapture
        let allowDisplay = interactiveDesktop ||
            (profile.enableParavirtualizedGPU && profile.securityPolicy.allowHostFramebufferCapture)
        let netAttachment = profile.securityPolicy.networkPolicy.attachmentKind
        return VMDeviceLockdownPlan(
            attachesHostDirectorySharing: false, // Never attached in multi-tenant VMs
            attachesClipboardConsole: false,     // Zero VZSpiceAgent / console devices
            attachesSerialConsole: false,        // Never attach host-logged serial ports
            attachesGraphicsFramebuffer: allowDisplay,
            attachesHIDInput: interactiveDesktop,
            attachesUSBKeyboard: interactiveDesktop,
            attachesPointingDevice: interactiveDesktop,
            attachesAudioOrCamera: false,
            attachesUSBControllers: false,
            attachesMemoryBalloon: false,
            attachesNetworkInterface: netAttachment != .none,
            networkAttachment: netAttachment
        )
    }
}

/// Protocol abstracting macOS VM execution backends (native `Virtualization.framework`,
/// Tart/OCI-image runners, or in-memory mock drivers for tests).
protocol MacOSVMDriver: Sendable {
    var driverName: String { get }

    /// Validates whether this driver can boot macOS guests on the current host.
    func checkHostSupport() throws

    /// Boots a prepared VM instance backed by its ephemeral disk snapshot.
    func startVM(_ instance: VMInstance) async throws

    /// Requests a graceful guest shutdown, escalating to force-kill if `force` is true
    /// or `gracefulTimeout` expires.
    func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws

    /// Returns whether the driver currently has an active running VM for `id`.
    func isRunning(id: UUID) async -> Bool

    /// Samples live resource usage for a running VM, or `nil` if not running.
    func metrics(for id: UUID) async -> VMResourceMetrics?
}

#if canImport(Virtualization) && arch(arm64)
/// Delegate bridge notifying `VirtualizationFrameworkVMDriver` when a guest halts or stops
/// with an error outside an explicit `stopVM` call so the userspace network bridge & relay
/// are never leaked.
private final class VZMachineLifecycleDelegate: NSObject, VZVirtualMachineDelegate, @unchecked Sendable {
    private let onStop: @Sendable () -> Void

    init(onStop: @escaping @Sendable () -> Void) {
        self.onStop = onStop
        super.init()
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        onStop()
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        onStop()
    }
}

/// Thread-safe handle wrapping a `VZVirtualMachine` and its dedicated dispatch queue.
private final class VZMachineHandle: @unchecked Sendable {
    let machine: VZVirtualMachine
    let queue: DispatchQueue
    let startedAt: Date
    let allocatedMemoryBytes: UInt64
    let diskPath: String
    let networkBridge: UserspaceNetworkBridge?
    let lifecycleDelegate: VZMachineLifecycleDelegate

    init(
        machine: VZVirtualMachine,
        queue: DispatchQueue,
        allocatedMemoryBytes: UInt64,
        diskPath: String,
        networkBridge: UserspaceNetworkBridge? = nil,
        lifecycleDelegate: VZMachineLifecycleDelegate
    ) {
        self.machine = machine
        self.queue = queue
        self.startedAt = Date()
        self.allocatedMemoryBytes = allocatedMemoryBytes
        self.diskPath = diskPath
        self.networkBridge = networkBridge
        self.lifecycleDelegate = lifecycleDelegate
    }

    deinit {
        networkBridge?.stop()
    }
}

/// Native Apple Silicon macOS VM driver backed by `Virtualization.framework` (`VZVirtualMachine`).
///
/// Enforces:
/// - Zero host folder mounts (`directorySharingDevices = []`)
/// - Zero host `vmnet` NAT (`VZNATNetworkDeviceAttachment` unconditionally rejected)
/// - Userspace `VZFileHandleNetworkDeviceAttachment` over `socketpair` + mandatory Ditto Egress Relay
/// - Capped vCPU and RAM quotas
/// - Paravirtualized Metal GPU (`VZMacGraphicsDeviceConfiguration`) for macOS 14+ guests
/// - Ephemeral APFS-cloned disk attachment
/// - Clean graceful stop (`requestStopMachine`) with timeout fallback to force-stop (`stop`)
actor VirtualizationFrameworkVMDriver: MacOSVMDriver {
    typealias EgressRelayFactory = @Sendable (EgressTunnelConfig) throws -> any EgressRelayTransport

    nonisolated let driverName = "Virtualization.framework"
    private let relayFactory: EgressRelayFactory
    private var handles: [UUID: VZMachineHandle] = [:]

    init(
        relayFactory: @escaping EgressRelayFactory = { tunnel in
            guard let endpoint = tunnel.endpoint, !endpoint.isEmpty else {
                throw EgressRelayError.relayUnconfigured
            }
            let client = DittoEgressRelayClient(endpoint: endpoint)
            try client.connect()
            return client
        }
    ) {
        self.relayFactory = relayFactory
    }

    nonisolated func checkHostSupport() throws {
        guard VZVirtualMachine.isSupported else {
            throw MacOSVMError.unsupportedHost("Virtualization.framework is not supported on this Mac")
        }
    }

    func startVM(_ instance: VMInstance) async throws {
        try instance.profile.validate()

        let (configuration, networkBridge) = try buildConfiguration(for: instance)
        do {
            try configuration.validate()
            try networkBridge?.start()
        } catch {
            networkBridge?.stop()
            throw error
        }

        let vmQueue = DispatchQueue(label: "com.mac-runner.vz.\(instance.id.uuidString)")
        let machine = VZVirtualMachine(configuration: configuration, queue: vmQueue)
        let vmID = instance.id
        let machineObjectID = ObjectIdentifier(machine)
        let lifecycleDelegate = VZMachineLifecycleDelegate { [weak self, weak networkBridge] in
            // Immediately stop the userspace network bridge & relay on guest-initiated shutdown,
            // then remove the stopped VM handle from the driver actor.
            networkBridge?.stop()
            Task { [weak self] in
                await self?.cleanupStoppedVM(id: vmID, machineObjectID: machineObjectID)
            }
        }
        let handle = VZMachineHandle(
            machine: machine,
            queue: vmQueue,
            allocatedMemoryBytes: instance.profile.quota.memoryBytes,
            diskPath: instance.ephemeralDiskPath,
            networkBridge: networkBridge,
            lifecycleDelegate: lifecycleDelegate
        )

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                handle.queue.async {
                    handle.machine.delegate = handle.lifecycleDelegate
                    handle.machine.start { result in
                        switch result {
                        case .success:
                            continuation.resume()
                        case .failure(let error):
                            continuation.resume(throwing: MacOSVMError.driverError(error.localizedDescription))
                        }
                    }
                }
            }
        } catch {
            networkBridge?.stop()
            throw error
        }

        handles[instance.id] = handle
    }

    private func cleanupStoppedVM(id: UUID, machineObjectID: ObjectIdentifier) {
        guard let existing = handles[id], ObjectIdentifier(existing.machine) == machineObjectID else { return }
        existing.networkBridge?.stop()
        handles.removeValue(forKey: id)
    }

    func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws {
        guard let handle = handles[id] else { return }

        if !force {
            let requested = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                handle.queue.async {
                    guard handle.machine.canRequestStop else {
                        continuation.resume(returning: false)
                        return
                    }
                    do {
                        try handle.machine.requestStop()
                        continuation.resume(returning: true)
                    } catch {
                        continuation.resume(returning: false)
                    }
                }
            }

            if requested {
                let deadline = Date().addingTimeInterval(max(1, gracefulTimeout))
                while Date() < deadline {
                    let stopped = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                        handle.queue.async {
                            continuation.resume(returning: handle.machine.state == .stopped || handle.machine.state == .error)
                        }
                    }
                    if stopped {
                        handle.networkBridge?.stop()
                        handles.removeValue(forKey: id)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }

        // Force-stop fallback (or immediate force-kill)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            handle.queue.async {
                guard handle.machine.canStop else {
                    continuation.resume()
                    return
                }
                handle.machine.stop { error in
                    if let error {
                        continuation.resume(throwing: MacOSVMError.driverError(error.localizedDescription))
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
        handle.networkBridge?.stop()
        handles.removeValue(forKey: id)
    }

    func isRunning(id: UUID) async -> Bool {
        guard let handle = handles[id] else { return false }
        return await withCheckedContinuation { continuation in
            handle.queue.async {
                continuation.resume(returning: handle.machine.state == .running || handle.machine.state == .starting)
            }
        }
    }

    func metrics(for id: UUID) async -> VMResourceMetrics? {
        guard let handle = handles[id] else { return nil }
        let diskSize = (try? FileManager.default.attributesOfItem(atPath: handle.diskPath)[.size] as? UInt64) ?? 0
        return VMResourceMetrics(
            cpuPercent: 0,
            memoryBytes: handle.allocatedMemoryBytes,
            diskBytes: diskSize,
            uptimeSeconds: max(0, Date().timeIntervalSince(handle.startedAt))
        )
    }

    /// Builds a hardened `VZVirtualMachineConfiguration` for a macOS 14+ guest.
    private func buildConfiguration(
        for instance: VMInstance
    ) throws -> (VZVirtualMachineConfiguration, UserspaceNetworkBridge?) {
        let profile = instance.profile
        let config = VZVirtualMachineConfiguration()

        // Boot loader
        config.bootLoader = VZMacOSBootLoader()

        // Platform (Hardware Model + Machine Identifier + Auxiliary Storage)
        let platform = VZMacPlatformConfiguration()
        guard let modelPath = profile.hardwareModelPath,
              let modelData = try? HostSecurityVerifier.readRegularFileSafely(atPath: modelPath, maxBytes: 1 * 1024 * 1024),
              let loadedModel = VZMacHardwareModel(dataRepresentation: modelData) else {
            throw MacOSVMError.invalidProfile(
                "A valid non-symlink --hardware-model (VZMacHardwareModel data representation) is required to boot a macOS guest with Virtualization.framework"
            )
        }
        guard loadedModel.isSupported else {
            throw MacOSVMError.unsupportedHost("Hardware model in '\(modelPath)' is not supported on this host")
        }
        platform.hardwareModel = loadedModel
        platform.machineIdentifier = VZMacMachineIdentifier()

        guard let auxPath = instance.auxiliaryStoragePath,
              Self.isRegularNonSymlinkFileInside(auxPath, workspace: instance.workspaceDirectory) else {
            throw MacOSVMError.invalidProfile(
                "A cloned non-symlink auxiliary storage image (--aux-storage) inside the VM workspace is required to boot an installed macOS guest with Virtualization.framework"
            )
        }
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: URL(fileURLWithPath: auxPath))
        config.platform = platform

        // Capped CPU and memory quotas
        let clampedCPUs = min(
            max(profile.quota.vcpus, VZVirtualMachineConfiguration.minimumAllowedCPUCount),
            VZVirtualMachineConfiguration.maximumAllowedCPUCount
        )
        let clampedMemory = min(
            max(profile.quota.memoryBytes, VZVirtualMachineConfiguration.minimumAllowedMemorySize),
            VZVirtualMachineConfiguration.maximumAllowedMemorySize
        )
        config.cpuCount = clampedCPUs
        config.memorySize = clampedMemory

        let devicePlan = VMDeviceLockdownPlan.plan(for: profile)

        // Paravirtualized Metal GPU (required for Apple Silicon ML / MLX / Xcode workloads & macOS GUI).
        // - In Tier 2 Confidential / public_pool (`allowHostFramebufferCapture == false`, `allowInteractiveDesktop == false`),
        //   attach zero host-capturable display / HID / audio / USB / balloon / console surfaces.
        // - In explicit opt-in `owner_only` Interactive Desktop mode (`allowInteractiveDesktop == true`),
        //   attach `VZMacGraphicsDeviceConfiguration` + `VZUSBKeyboardConfiguration` +
        //   `VZUSBScreenCoordinatePointingDeviceConfiguration` (+ `VZMacTrackpadConfiguration` on macOS 13+).
        if devicePlan.attachesGraphicsFramebuffer {
            let graphics = VZMacGraphicsDeviceConfiguration()
            graphics.displays = [
                VZMacGraphicsDisplayConfiguration(
                    widthInPixels: profile.displayWidthPixels,
                    heightInPixels: profile.displayHeightPixels,
                    pixelsPerInch: profile.displayPixelsPerInch
                )
            ]
            config.graphicsDevices = [graphics]
        } else {
            config.graphicsDevices = []
        }

        if devicePlan.attachesUSBKeyboard {
            config.keyboards = [VZUSBKeyboardConfiguration()]
        } else {
            config.keyboards = []
        }

        if devicePlan.attachesPointingDevice {
            config.pointingDevices = [
                VZUSBScreenCoordinatePointingDeviceConfiguration(),
                VZMacTrackpadConfiguration()
            ]
        } else {
            config.pointingDevices = []
        }

        config.audioDevices = []
        config.usbControllers = []
        config.memoryBalloonDevices = []

        // Ephemeral APFS-cloned disk storage (verify non-symlink regular file inside VM workspace)
        guard Self.isRegularNonSymlinkFileInside(instance.ephemeralDiskPath, workspace: instance.workspaceDirectory) else {
            throw MacOSVMError.invalidProfile("Ephemeral VM disk image must be a regular non-symlink file inside the VM workspace")
        }
        let diskURL = URL(fileURLWithPath: instance.ephemeralDiskPath)
        let diskAttachment = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: diskAttachment)]

        // Zero-LAN, zero-home-IP network isolation:
        // - `.none`: air-gapped (zero NICs)
        // - `.userspaceFileHandle`: VZFileHandleNetworkDeviceAttachment over AF_UNIX SOCK_DGRAM socketpair
        //   routed strictly through Ditto Egress Relay (fail-closed, zero root pfctl)
        // - `.hostNAT`: unconditionally rejected (NEVER fall back to VZNATNetworkDeviceAttachment!)
        var networkBridge: UserspaceNetworkBridge?
        switch devicePlan.networkAttachment {
        case .none:
            config.networkDevices = []
        case .hostNAT:
            throw MacOSVMError.securityPolicyViolation(
                "VZNATNetworkDeviceAttachment is unconditionally forbidden in multi-tenant & Tier 2 VMs; use egress-tunnel (VZFileHandleNetworkDeviceAttachment) or none"
            )
        case .userspaceFileHandle:
            try profile.securityPolicy.networkPolicy.egressPolicy.validateForCurrentRuntime()
            guard let tunnel = profile.securityPolicy.networkPolicy.egressTunnel else {
                throw MacOSVMError.networkIsolationFailed(
                    "egress-tunnel mode requires a configured Ditto Egress Relay (fail-closed; no host NAT fallback)"
                )
            }
            let relayTransport = try relayFactory(tunnel)
            guard relayTransport.isConnected else {
                throw MacOSVMError.networkIsolationFailed(
                    "Ditto Egress Relay '\(relayTransport.endpoint)' is offline (fail-closed; refusing host NAT fallback)"
                )
            }
            let bridge = try UserspaceNetworkBridge(
                config: UserspaceNetworkBridgeConfig.from(
                    tunnelConfig: tunnel,
                    egressPolicy: profile.securityPolicy.networkPolicy.egressPolicy
                ),
                relay: relayTransport
            )
            let networkDevice = VZVirtioNetworkDeviceConfiguration()
            networkDevice.attachment = VZFileHandleNetworkDeviceAttachment(fileHandle: bridge.guestFileHandle)
            config.networkDevices = [networkDevice]
            networkBridge = bridge
        }

        // Entropy device
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // STRICT MULTI-TENANT & TIER 2 INVARIANTS:
        // - Zero host folder mounts (`directorySharingDevices = []`)
        // - Zero clipboard / virtio console sharing (`consoleDevices = []`)
        // - Zero host-logged serial consoles (`serialPorts = []`)
        // - Zero host-guest vsock channels (`socketDevices = []`)
        config.directorySharingDevices = []
        config.consoleDevices = []
        config.serialPorts = []
        config.socketDevices = []

        return (config, networkBridge)
    }

    private static func isRegularNonSymlinkFileInside(_ filePath: String, workspace: String) -> Bool {
        var st = stat()
        guard lstat(filePath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        let resolvedWorkspace = URL(fileURLWithPath: workspace).standardizedFileURL.resolvingSymlinksInPath().path
        let resolvedFile = URL(fileURLWithPath: filePath).standardizedFileURL.resolvingSymlinksInPath().path
        return resolvedFile.hasPrefix(resolvedWorkspace + "/")
    }
}
#else
/// Fallback driver on non-Apple-Silicon or platforms without Virtualization.framework.
actor VirtualizationFrameworkVMDriver: MacOSVMDriver {
    nonisolated let driverName = "Virtualization.framework (unavailable)"

    nonisolated func checkHostSupport() throws {
        throw MacOSVMError.unsupportedHost("macOS Virtualization.framework requires Apple Silicon (arm64)")
    }

    func startVM(_ instance: VMInstance) async throws {
        try checkHostSupport()
    }

    func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws {
        try checkHostSupport()
    }

    func isRunning(id: UUID) async -> Bool { false }

    func metrics(for id: UUID) async -> VMResourceMetrics? { nil }
}
#endif

/// Deterministic in-memory VM driver for unit tests, dry-run validation, and CI environments
/// without virtualization entitlements.
actor InMemoryVMDriver: MacOSVMDriver {
    nonisolated let driverName = "InMemoryVMDriver"

    private var runningVMs: [UUID: (instance: VMInstance, startedAt: Date)] = [:]
    private(set) var startHistory: [UUID] = []
    private(set) var stopHistory: [(id: UUID, force: Bool)] = []
    var failStartWith: MacOSVMError?
    var hostSupported: Bool
    let hostPhysicalCPUs: Int
    let hostMemoryBytes: UInt64

    init(
        hostSupported: Bool = true,
        hostPhysicalCPUs: Int = ProcessInfo.processInfo.processorCount,
        hostMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        self.hostSupported = hostSupported
        self.hostPhysicalCPUs = hostPhysicalCPUs
        self.hostMemoryBytes = hostMemoryBytes
    }

    nonisolated func checkHostSupport() throws {
        // Checked synchronously; tests can override via actor-isolated failure injection if needed.
    }

    func setFailStart(_ error: MacOSVMError?) {
        failStartWith = error
    }

    func startVM(_ instance: VMInstance) async throws {
        if !hostSupported {
            throw MacOSVMError.unsupportedHost("Simulated unsupported host")
        }
        if let error = failStartWith {
            throw error
        }
        try instance.profile.validate(
            hostPhysicalCPUs: hostPhysicalCPUs,
            hostMemoryBytes: hostMemoryBytes
        )
        runningVMs[instance.id] = (instance, Date())
        startHistory.append(instance.id)
    }

    func stopVM(id: UUID, force: Bool, gracefulTimeout: TimeInterval) async throws {
        runningVMs.removeValue(forKey: id)
        stopHistory.append((id, force))
    }

    func isRunning(id: UUID) async -> Bool {
        runningVMs[id] != nil
    }

    func metrics(for id: UUID) async -> VMResourceMetrics? {
        guard let entry = runningVMs[id] else { return nil }
        return VMResourceMetrics(
            cpuPercent: 12.5,
            memoryBytes: entry.instance.profile.quota.memoryBytes / 2,
            diskBytes: entry.instance.profile.quota.diskBytes / 4,
            uptimeSeconds: max(0, Date().timeIntervalSince(entry.startedAt))
        )
    }
}
