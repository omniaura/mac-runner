import ApplicationServices
import CoreGraphics
import CryptoKit
import Darwin
import Foundation

// MARK: - Owner-Only Interactive Desktop Models & Errors

/// Errors thrown by the `owner_only` Interactive Remote Desktop controller or loopback tunnel.
enum OwnerDesktopError: LocalizedError, Equatable {
    case forbiddenInPublicPool(String)
    case desktopDisabled(String)
    case nonLoopbackBindForbidden(String)
    case unauthorizedTunnelAccess(String)
    case invalidAction(String)
    case invalidApplication(String)
    case invalidURL(String)
    case commandFailed(String)
    case screenCaptureFailed(String)
    case tunnelBindFailed(String)
    case requestTimedOut(String)

    var errorDescription: String? {
        switch self {
        case .forbiddenInPublicPool(let reason):
            return "Interactive desktop is unconditionally forbidden in public_pool (fail-closed): \(reason)"
        case .desktopDisabled(let reason):
            return "Interactive desktop is not enabled on this worker (pass --enable-desktop in owner_only mode): \(reason)"
        case .nonLoopbackBindForbidden(let host):
            return "Remote desktop tunnel MUST bind strictly to 127.0.0.1 (loopback-only); refusing '\(host)'"
        case .unauthorizedTunnelAccess(let reason):
            return "Unauthorized remote desktop tunnel request: \(reason)"
        case .invalidAction(let reason):
            return "Invalid desktop_input action: \(reason)"
        case .invalidApplication(let reason):
            return "Invalid macOS application target: \(reason)"
        case .invalidURL(let reason):
            return "Invalid browser URL: \(reason)"
        case .commandFailed(let reason):
            return "Desktop command failed: \(reason)"
        case .screenCaptureFailed(let reason):
            return "Desktop screen capture failed: \(reason)"
        case .tunnelBindFailed(let reason):
            return "Failed to bind loopback remote desktop tunnel: \(reason)"
        case .requestTimedOut(let reason):
            return "Desktop request timed out before execution: \(reason)"
        }
    }
}

/// Configuration for `owner_only` Interactive Remote Desktop mode (`--enable-desktop`).
/// Strictly rejected when `accessPolicy == .publicPool` or `bindHost != "127.0.0.1"`.
struct OwnerDesktopConfig: Codable, Sendable, Equatable {
    static let loopbackHost = "127.0.0.1"
    static let defaultDisplayWidth = 1920
    static let defaultDisplayHeight = 1080
    static let defaultDisplayPPI = 144

    /// Must be `.ownerOnly` when `enabled == true` (fail-closed rejected for `.publicPool`).
    var accessPolicy: WorkerAccessPolicy
    /// Explicit opt-in flag (`--enable-desktop`). Defaults to `false`.
    var enabled: Bool
    /// Bind address for the authenticated loopback remote desktop bridge. MUST be `127.0.0.1`.
    var bindHost: String
    /// Local port (`0` for ephemeral OS-assigned loopback port).
    var tunnelPort: UInt16
    /// Target display geometry for `Virtualization.framework` `VZMacGraphicsDeviceConfiguration`.
    var displayWidthPixels: Int
    var displayHeightPixels: Int
    var displayPixelsPerInch: Int
    /// Optional VNC / Screen Sharing port inside loopback tunnel forwarding (default 5900 on 127.0.0.1).
    var vncLoopbackPort: UInt16

    init(
        accessPolicy: WorkerAccessPolicy = .ownerOnly,
        enabled: Bool = false,
        bindHost: String = OwnerDesktopConfig.loopbackHost,
        tunnelPort: UInt16 = 0,
        displayWidthPixels: Int = OwnerDesktopConfig.defaultDisplayWidth,
        displayHeightPixels: Int = OwnerDesktopConfig.defaultDisplayHeight,
        displayPixelsPerInch: Int = OwnerDesktopConfig.defaultDisplayPPI,
        vncLoopbackPort: UInt16 = 5900
    ) {
        self.accessPolicy = accessPolicy
        self.enabled = enabled
        self.bindHost = bindHost
        self.tunnelPort = tunnelPort
        self.displayWidthPixels = max(640, displayWidthPixels)
        self.displayHeightPixels = max(480, displayHeightPixels)
        self.displayPixelsPerInch = max(72, displayPixelsPerInch)
        self.vncLoopbackPort = vncLoopbackPort
    }

    /// Validates all fail-closed invariants:
    /// 1. `public_pool` MUST NEVER enable interactive desktop.
    /// 2. `bindHost` MUST ALWAYS be `127.0.0.1` (never `0.0.0.0`, `::`, or LAN IPs).
    func validate() throws {
        if enabled && accessPolicy != .ownerOnly {
            throw OwnerDesktopError.forbiddenInPublicPool(
                "access_policy='\(accessPolicy.rawValue)' cannot enable --enable-desktop / ownerInteractiveDesktop"
            )
        }
        let normalizedHost = bindHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedHost == Self.loopbackHost else {
            throw OwnerDesktopError.nonLoopbackBindForbidden(bindHost)
        }
    }
}

/// Inspectable status snapshot returned by `desktop_status` and the loopback tunnel `/status` endpoint.
struct OwnerDesktopStatus: Codable, Sendable, Equatable {
    var enabled: Bool
    var accessPolicy: String
    var backend: String
    var bindHost: String
    var tunnelPort: UInt16?
    var relayAuthenticated: Bool
    var displayWidthPixels: Int
    var displayHeightPixels: Int
    var displayPixelsPerInch: Int
    var accessibilityTrusted: Bool
    var screenCaptureAvailable: Bool
    var screenSharingListeningLoopback: Bool
    var virtualizationSupported: Bool
    /// True when this worker is configured to attach interactive desktop devices to started VMs.
    var vmInteractiveDesktopConfigured: Bool
    /// Live VM device attachment state (true only while at least one VM with that device plan is running).
    var vmDisplayAttached: Bool
    var vmKeyboardAttached: Bool
    var vmPointerAttached: Bool
    var vmBaseImageConfigured: Bool
    var vmGuestImageNote: String?
}

/// Captured screenshot returned by `desktop_screenshot`.
struct OwnerDesktopScreenshot: Codable, Sendable, Equatable {
    var format: String
    var width: Int
    var height: Int
    var bytesCount: Int
    var sha256: String
    var dataBase64: String
    var capturedAt: String
}

/// Input event dispatched by `desktop_input` (pointer move/click/double-click/right-click/scroll, key/type text).
struct OwnerDesktopInputRequest: Codable, Sendable, Equatable {
    var action: String
    var x: Double?
    var y: Double?
    var text: String?
    var keyCode: Int?
    var modifiers: [String]?
    var deltaY: Int?
    var dryRun: Bool?
}

/// Result returned by `desktop_input`.
struct OwnerDesktopInputResult: Codable, Sendable, Equatable {
    var ok: Bool
    var action: String
    var delivered: Bool
    var dryRun: Bool
    var x: Double?
    var y: Double?
    var detail: String
}

/// Request payload for `open_app` (native macOS app launch and/or browser URL open).
struct OwnerDesktopOpenAppRequest: Codable, Sendable, Equatable {
    var app: String?
    var bundleId: String?
    var url: String?
    var background: Bool?
    var dryRun: Bool?
}

/// Result returned by `open_app`.
struct OwnerDesktopOpenAppResult: Codable, Sendable, Equatable {
    var ok: Bool
    var target: String
    var url: String?
    var launched: Bool
    var dryRun: Bool
    var detail: String
}

// MARK: - Protocol Abstraction for Deterministic Testing & Live macOS Execution

/// Abstraction for native macOS GUI operations (screen capture, HID input injection, app/browser launch).
protocol OwnerDesktopBackend: Sendable {
    var backendName: String { get }
    func probeCapabilities() -> (accessibilityTrusted: Bool, screenCaptureAvailable: Bool, displayWidth: Int, displayHeight: Int)
    func captureScreenshot(format: String, maxBytes: Int) throws -> OwnerDesktopScreenshot
    func performInput(_ request: OwnerDesktopInputRequest) throws -> OwnerDesktopInputResult
    func openApplication(_ request: OwnerDesktopOpenAppRequest) throws -> OwnerDesktopOpenAppResult
}

/// Live macOS desktop backend using `/usr/sbin/screencapture`, `CGEvent` HID synthesis,
/// and `/usr/bin/open` (for native macOS apps & browsers like Safari / Chrome / Calculator / TextEdit).
struct NativeMacOSDesktopBackend: OwnerDesktopBackend {
    static let defaultMaxScreenshotBytes = 4 * 1024 * 1024
    static let hardMaxScreenshotBytes = 8 * 1024 * 1024

    let backendName = "native-macos-owner-desktop"

    func probeCapabilities() -> (accessibilityTrusted: Bool, screenCaptureAvailable: Bool, displayWidth: Int, displayHeight: Int) {
        let axTrusted = AXIsProcessTrusted()
        let scAvailable = FileManager.default.isExecutableFile(atPath: "/usr/sbin/screencapture")
        let mainDisplay = CGMainDisplayID()
        let width = Int(CGDisplayPixelsWide(mainDisplay))
        let height = Int(CGDisplayPixelsHigh(mainDisplay))
        return (
            accessibilityTrusted: axTrusted,
            screenCaptureAvailable: scAvailable,
            displayWidth: width > 0 ? width : OwnerDesktopConfig.defaultDisplayWidth,
            displayHeight: height > 0 ? height : OwnerDesktopConfig.defaultDisplayHeight
        )
    }

    func captureScreenshot(format: String, maxBytes: Int) throws -> OwnerDesktopScreenshot {
        let normalizedFormat = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedFormat == "png" || normalizedFormat == "jpg" || normalizedFormat == "jpeg" else {
            throw OwnerDesktopError.screenCaptureFailed("Unsupported screenshot format '\(format)' (use png or jpg)")
        }
        let scFormat = normalizedFormat == "jpeg" ? "jpg" : normalizedFormat
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/screencapture") else {
            throw OwnerDesktopError.screenCaptureFailed("/usr/sbin/screencapture not found")
        }

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-runner-desktop-\(UUID().uuidString).\(scFormat)")
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-t", scFormat, tmpFile.path]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0 else {
            let errMsg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw OwnerDesktopError.screenCaptureFailed(
                errMsg.isEmpty ? "screencapture exited with status \(proc.terminationStatus)" : errMsg
            )
        }

        let imageData = try Data(contentsOf: tmpFile)
        guard !imageData.isEmpty else {
            throw OwnerDesktopError.screenCaptureFailed("screencapture produced an empty image")
        }

        let effectiveMax = max(16 * 1024, min(maxBytes, Self.hardMaxScreenshotBytes))
        guard imageData.count <= effectiveMax else {
            throw OwnerDesktopError.screenCaptureFailed(
                "Captured screenshot (\(imageData.count) bytes) exceeded maxBytes (\(effectiveMax)); try format='jpg'"
            )
        }

        let (width, height) = Self.parseImageDimensions(data: imageData, format: scFormat)
        let digest = SHA256.hash(data: imageData).map { String(format: "%02x", $0) }.joined()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        return OwnerDesktopScreenshot(
            format: scFormat,
            width: width,
            height: height,
            bytesCount: imageData.count,
            sha256: digest,
            dataBase64: imageData.base64EncodedString(),
            capturedAt: formatter.string(from: Date())
        )
    }

    func performInput(_ request: OwnerDesktopInputRequest) throws -> OwnerDesktopInputResult {
        let action = request.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dryRun = request.dryRun ?? false

        switch action {
        case "move", "click", "double_click", "right_click":
            guard let x = request.x, let y = request.y, x.isFinite, y.isFinite, x >= 0, y >= 0 else {
                throw OwnerDesktopError.invalidAction("\(action) requires non-negative finite x and y coordinates")
            }
            if dryRun {
                return OwnerDesktopInputResult(
                    ok: true,
                    action: action,
                    delivered: false,
                    dryRun: true,
                    x: x,
                    y: y,
                    detail: "Validated \(action) at (\(Int(x)), \(Int(y))) [dry-run]"
                )
            }
            guard AXIsProcessTrusted() else {
                throw OwnerDesktopError.commandFailed("Accessibility permission (AXIsProcessTrusted) required to deliver HID input")
            }
            let point = CGPoint(x: x, y: y)
            let flags = Self.eventFlags(from: request.modifiers)
            switch action {
            case "move":
                guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
                    throw OwnerDesktopError.commandFailed("Failed to construct CGEvent mouseMoved")
                }
                ev.flags = flags
                ev.post(tap: .cghidEventTap)
            case "click":
                try Self.postMouseClick(at: point, button: .left, clickCount: 1, flags: flags)
            case "double_click":
                try Self.postMouseClick(at: point, button: .left, clickCount: 2, flags: flags)
            case "right_click":
                try Self.postMouseClick(at: point, button: .right, clickCount: 1, flags: flags)
            default:
                break
            }
            return OwnerDesktopInputResult(
                ok: true,
                action: action,
                delivered: true,
                dryRun: false,
                x: x,
                y: y,
                detail: "Delivered \(action) at (\(Int(x)), \(Int(y)))"
            )

        case "scroll":
            let delta = request.deltaY ?? 0
            if dryRun {
                return OwnerDesktopInputResult(
                    ok: true,
                    action: action,
                    delivered: false,
                    dryRun: true,
                    x: request.x,
                    y: request.y,
                    detail: "Validated scroll deltaY=\(delta) [dry-run]"
                )
            }
            guard AXIsProcessTrusted() else {
                throw OwnerDesktopError.commandFailed("Accessibility permission required for scroll input")
            }
            guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(clamping: delta), wheel2: 0, wheel3: 0) else {
                throw OwnerDesktopError.commandFailed("Failed to construct CGEvent scroll")
            }
            ev.post(tap: .cghidEventTap)
            return OwnerDesktopInputResult(
                ok: true,
                action: action,
                delivered: true,
                dryRun: false,
                x: request.x,
                y: request.y,
                detail: "Delivered scroll deltaY=\(delta)"
            )

        case "key":
            guard let keyCode = request.keyCode, (0...127).contains(keyCode) else {
                throw OwnerDesktopError.invalidAction("key action requires keyCode in 0...127")
            }
            if dryRun {
                return OwnerDesktopInputResult(
                    ok: true,
                    action: action,
                    delivered: false,
                    dryRun: true,
                    x: nil,
                    y: nil,
                    detail: "Validated keyCode=\(keyCode) [dry-run]"
                )
            }
            guard AXIsProcessTrusted() else {
                throw OwnerDesktopError.commandFailed("Accessibility permission required for keyboard input")
            }
            let flags = Self.eventFlags(from: request.modifiers)
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
                throw OwnerDesktopError.commandFailed("Failed to construct keyboard CGEvent")
            }
            down.flags = flags
            up.flags = flags
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return OwnerDesktopInputResult(
                ok: true,
                action: action,
                delivered: true,
                dryRun: false,
                x: nil,
                y: nil,
                detail: "Delivered keyCode=\(keyCode)"
            )

        case "type":
            guard let text = request.text, !text.isEmpty, text.count <= 1024 else {
                throw OwnerDesktopError.invalidAction("type action requires non-empty text <= 1024 characters")
            }
            if dryRun {
                return OwnerDesktopInputResult(
                    ok: true,
                    action: action,
                    delivered: false,
                    dryRun: true,
                    x: nil,
                    y: nil,
                    detail: "Validated type (\(text.count) chars) [dry-run]"
                )
            }
            guard AXIsProcessTrusted() else {
                throw OwnerDesktopError.commandFailed("Accessibility permission required for text typing")
            }
            let utf16 = Array(text.utf16)
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                throw OwnerDesktopError.commandFailed("Failed to construct unicode typing CGEvent")
            }
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return OwnerDesktopInputResult(
                ok: true,
                action: action,
                delivered: true,
                dryRun: false,
                x: nil,
                y: nil,
                detail: "Typed \(text.count) Unicode characters"
            )

        default:
            throw OwnerDesktopError.invalidAction("Unsupported action '\(request.action)' (allowed: move, click, double_click, right_click, scroll, key, type)")
        }
    }

    func openApplication(_ request: OwnerDesktopOpenAppRequest) throws -> OwnerDesktopOpenAppResult {
        let appName = request.app?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleId = request.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawURL = request.url?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dryRun = request.dryRun ?? false

        if let appName, !appName.isEmpty {
            guard !appName.contains("\0"), !appName.contains("/"), !appName.hasPrefix("-"),
                  appName.range(of: #"^[A-Za-z0-9 ._-]{1,128}$"#, options: .regularExpression) != nil else {
                throw OwnerDesktopError.invalidApplication("Application name '\(appName)' contains invalid characters")
            }
        }
        if let bundleId, !bundleId.isEmpty {
            guard bundleId.range(of: #"^[A-Za-z0-9.-]{2,128}$"#, options: .regularExpression) != nil else {
                throw OwnerDesktopError.invalidApplication("Bundle ID '\(bundleId)' is invalid")
            }
        }
        if let rawURL, !rawURL.isEmpty {
            guard !rawURL.hasPrefix("-"),
                  !rawURL.contains("\0"),
                  !rawURL.contains("\n"),
                  !rawURL.contains("\r"),
                  let parsed = URL(string: rawURL),
                  let scheme = parsed.scheme?.lowercased(),
                  ["http", "https", "about"].contains(scheme) else {
                throw OwnerDesktopError.invalidURL("URL '\(rawURL)' must use http://, https://, or about:blank without control characters")
            }
            if scheme == "about" && rawURL.lowercased() != "about:blank" {
                throw OwnerDesktopError.invalidURL("Only about:blank is permitted for about: URLs")
            }
        }

        var args: [String] = []
        if request.background ?? true {
            args.append("-g")
        }
        let targetLabel: String
        if let bundleId, !bundleId.isEmpty {
            args.append(contentsOf: ["-b", bundleId])
            targetLabel = bundleId
        } else if let appName, !appName.isEmpty {
            args.append(contentsOf: ["-a", appName])
            targetLabel = appName
        } else if let rawURL, !rawURL.isEmpty {
            targetLabel = "default-browser"
        } else {
            throw OwnerDesktopError.invalidApplication("open_app requires at least one of app, bundleId, or url")
        }

        if let rawURL, !rawURL.isEmpty {
            args.append(rawURL)
        }

        if dryRun {
            return OwnerDesktopOpenAppResult(
                ok: true,
                target: targetLabel,
                url: rawURL,
                launched: false,
                dryRun: true,
                detail: "Validated /usr/bin/open \(args.joined(separator: " ")) [dry-run]"
            )
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        guard proc.terminationStatus == 0 else {
            let errMsg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw OwnerDesktopError.commandFailed(
                errMsg.isEmpty ? "/usr/bin/open exited with status \(proc.terminationStatus)" : errMsg
            )
        }

        return OwnerDesktopOpenAppResult(
            ok: true,
            target: targetLabel,
            url: rawURL,
            launched: true,
            dryRun: false,
            detail: "Launched \(targetLabel)" + (rawURL.map { " with \($0)" } ?? "")
        )
    }

    // MARK: - Helpers

    private static func postMouseClick(at point: CGPoint, button: CGMouseButton, clickCount: Int64, flags: CGEventFlags) throws {
        let downType: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: button) else {
            throw OwnerDesktopError.commandFailed("Failed to construct mouse click CGEvent")
        }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.mouseEventClickState, value: clickCount)
        up.setIntegerValueField(.mouseEventClickState, value: clickCount)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func eventFlags(from modifiers: [String]?) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers ?? [] {
            switch mod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "meta": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "opt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }
        return flags
    }

    /// Parses width/height directly from PNG IHDR header (bytes 16..23) or falls back to main display size.
    static func parseImageDimensions(data: Data, format: String) -> (Int, Int) {
        if format == "png", data.count >= 24 {
            let bytes = [UInt8](data.prefix(24))
            // PNG signature: 89 50 4E 47 0D 0A 1A 0A
            if bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
                let width = (Int(bytes[16]) << 24) | (Int(bytes[17]) << 16) | (Int(bytes[18]) << 8) | Int(bytes[19])
                let height = (Int(bytes[20]) << 24) | (Int(bytes[21]) << 16) | (Int(bytes[22]) << 8) | Int(bytes[23])
                if width > 0 && height > 0 {
                    return (width, height)
                }
            }
        }
        let mainDisplay = CGMainDisplayID()
        let w = Int(CGDisplayPixelsWide(mainDisplay))
        let h = Int(CGDisplayPixelsHigh(mainDisplay))
        return (w > 0 ? w : OwnerDesktopConfig.defaultDisplayWidth, h > 0 ? h : OwnerDesktopConfig.defaultDisplayHeight)
    }
}

// MARK: - Authenticated Loopback-Only Remote Desktop Tunnel Server (`127.0.0.1` ONLY)

/// Authenticated HTTP-over-loopback (`127.0.0.1` ONLY) remote desktop bridge designed to be
/// tunneled exclusively over the authenticated Ditto Egress Relay or local SSH/owner session.
///
/// Security invariants:
/// - Hard-binds `sin_addr = INADDR_LOOPBACK` (`127.0.0.1`) — NEVER `0.0.0.0` or LAN interfaces.
/// - Refuses to start if `accessPolicy != .ownerOnly` or `enabled == false`.
/// - Constant-time bearer token authentication (`SidecarAuth.verifyBearerHeader`) on every route.
/// - Zero unauthenticated endpoints; token is never logged.
/// Synchronizes request timeout (504) with queued actor execution so a desktop request
/// whose deadline has elapsed can NEVER begin side-effecting input or app-launch actions later,
/// and the timeout handler can tell whether execution had already started before the deadline.
final class OwnerDesktopRequestExpirationGate: @unchecked Sendable {
    private let lock = NSLock()
    private let deadlineUptime: TimeInterval
    private var expired = false
    private var started = false

    init(timeoutSeconds: TimeInterval) {
        self.deadlineUptime = ProcessInfo.processInfo.systemUptime + max(0.05, timeoutSeconds)
    }

    /// Marks the request expired and returns `true` if side-effect execution had already begun
    /// prior to expiration (so callers receive an explicit indeterminate-outcome signal).
    @discardableResult
    func markExpiredAndCheckIfStarted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        expired = true
        return started
    }

    func beginExecutionOrThrow() throws {
        lock.lock()
        defer { lock.unlock() }
        if expired || ProcessInfo.processInfo.systemUptime >= deadlineUptime {
            expired = true
            throw OwnerDesktopError.requestTimedOut("Request expired while queued; skipping desktop side effect")
        }
        started = true
    }

    var isExpired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return expired || ProcessInfo.processInfo.systemUptime >= deadlineUptime
    }
}

final class OwnerDesktopLoopbackTunnel: @unchecked Sendable {
    static let defaultRequestTimeoutSeconds: TimeInterval = 30.0

    let config: OwnerDesktopConfig
    private let authToken: String
    private let controller: OwnerDesktopController
    private let requestTimeoutSeconds: TimeInterval

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var boundPortValue: UInt16 = 0
    private var running = false
    private let acceptQueue = DispatchQueue(label: "com.mac-runner.owner-desktop-tunnel", qos: .userInitiated)

    var boundPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return boundPortValue
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    init(
        config: OwnerDesktopConfig,
        authToken: String,
        controller: OwnerDesktopController,
        requestTimeoutSeconds: TimeInterval = OwnerDesktopLoopbackTunnel.defaultRequestTimeoutSeconds
    ) throws {
        try config.validate()
        guard config.enabled else {
            throw OwnerDesktopError.desktopDisabled("OwnerDesktopLoopbackTunnel requires config.enabled == true")
        }
        guard !authToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OwnerDesktopError.unauthorizedTunnelAccess("Remote desktop tunnel requires a non-empty bearer token")
        }
        self.config = config
        self.authToken = authToken
        self.controller = controller
        self.requestTimeoutSeconds = max(0.05, requestTimeoutSeconds)
    }

    deinit {
        stop()
    }

    @discardableResult
    func start() throws -> UInt16 {
        try config.validate()
        lock.lock()
        if running {
            let port = boundPortValue
            lock.unlock()
            return port
        }
        lock.unlock()

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw OwnerDesktopError.tunnelBindFailed("socket() failed (errno \(errno))")
        }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        // Hard-bind strictly to 127.0.0.1 (INADDR_LOOPBACK). Never 0.0.0.0 / INADDR_ANY!
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = config.tunnelPort.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw OwnerDesktopError.tunnelBindFailed("bind(127.0.0.1:\(config.tunnelPort)) failed (errno \(err))")
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw OwnerDesktopError.tunnelBindFailed("listen() failed (errno \(err))")
        }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &actualLen)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw OwnerDesktopError.tunnelBindFailed("getsockname() failed (errno \(err))")
        }

        // Belt-and-suspenders verification that the kernel actually bound 127.0.0.1.
        guard actualAddr.sin_addr.s_addr == UInt32(INADDR_LOOPBACK).bigEndian else {
            Darwin.close(fd)
            throw OwnerDesktopError.nonLoopbackBindForbidden("Kernel socket address was not 127.0.0.1")
        }

        let resolvedPort = UInt16(bigEndian: actualAddr.sin_port)
        lock.lock()
        listenFD = fd
        boundPortValue = resolvedPort
        running = true
        lock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return resolvedPort
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        boundPortValue = 0
        lock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    /// Probes whether macOS Screen Sharing (RFB / VNC) is listening strictly on loopback.
    static func isLoopbackPortListening(_ port: UInt16) -> Bool {
        guard port > 0 else { return false }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    // MARK: - HTTP Request Loop

    private func acceptLoop(listenFD: Int32) {
        while isRunning {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            // Enforce peer is strictly 127.0.0.1
            guard clientAddr.sin_addr.s_addr == UInt32(INADDR_LOOPBACK).bigEndian else {
                Darwin.close(clientFD)
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ clientFD: Int32) {
        defer { Darwin.close(clientFD) }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let rawRequest = readHTTPRequest(fd: clientFD) else {
            return
        }

        // Constant-time bearer authentication on EVERY endpoint.
        guard SidecarAuth.verifyBearerHeader(rawRequest.headers["authorization"], expectedToken: authToken) else {
            sendJSONResponse(fd: clientFD, status: 401, statusText: "Unauthorized", body: ["error": "unauthorized"])
            return
        }

        let sema = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var status: Int = 500
            var statusText: String = "Internal Server Error"
            var data: Data = Data()
        }
        let box = Box()
        let expirationGate = OwnerDesktopRequestExpirationGate(timeoutSeconds: requestTimeoutSeconds)

        let task = Task {
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                switch (rawRequest.method, rawRequest.path) {
                case ("GET", "/v1/desktop/status"):
                    let status = await controller.status()
                    box.status = 200
                    box.statusText = "OK"
                    box.data = try encoder.encode(status)
                case ("POST", "/v1/desktop/screenshot"):
                    struct Req: Decodable { var format: String?; var maxBytes: Int? }
                    let req = rawRequest.body.isEmpty ? Req(format: nil, maxBytes: nil) : try JSONDecoder().decode(Req.self, from: rawRequest.body)
                    let shot = try await controller.captureScreenshot(
                        format: req.format ?? "png",
                        maxBytes: req.maxBytes ?? NativeMacOSDesktopBackend.defaultMaxScreenshotBytes,
                        expirationGate: expirationGate
                    )
                    box.status = 200
                    box.statusText = "OK"
                    box.data = try encoder.encode(shot)
                case ("POST", "/v1/desktop/input"):
                    let req = try JSONDecoder().decode(OwnerDesktopInputRequest.self, from: rawRequest.body)
                    let res = try await controller.performInput(req, expirationGate: expirationGate)
                    box.status = 200
                    box.statusText = "OK"
                    box.data = try encoder.encode(res)
                case ("POST", "/v1/desktop/open-app"):
                    let req = try JSONDecoder().decode(OwnerDesktopOpenAppRequest.self, from: rawRequest.body)
                    let res = try await controller.openApplication(req, expirationGate: expirationGate)
                    box.status = 200
                    box.statusText = "OK"
                    box.data = try encoder.encode(res)
                default:
                    box.status = 404
                    box.statusText = "Not Found"
                    box.data = try encoder.encode(["error": "not_found"])
                }
            } catch {
                box.status = 400
                box.statusText = "Bad Request"
                box.data = (try? JSONEncoder().encode(["error": error.localizedDescription])) ?? Data("{\"error\":\"desktop error\"}".utf8)
            }
            sema.signal()
        }

        let timeoutMs = max(50, Int(requestTimeoutSeconds * 1000))
        let waitResult = sema.wait(timeout: .now() + .milliseconds(timeoutMs))
        if waitResult == .timedOut {
            // Mark expired BEFORE cancelling; gate also checks deadlineUptime under lock so
            // no queued actor hop can begin a side effect after the timeout window expires.
            let alreadyStarted = expirationGate.markExpiredAndCheckIfStarted()
            task.cancel()
            if alreadyStarted {
                sendJSONResponse(
                    fd: clientFD,
                    status: 504,
                    statusText: "Gateway Timeout",
                    body: [
                        "error": "desktop request timed out while already executing (outcome indeterminate)",
                        "inProgress": "true"
                    ]
                )
            } else {
                sendJSONResponse(
                    fd: clientFD,
                    status: 504,
                    statusText: "Gateway Timeout",
                    body: [
                        "error": "desktop request timed out before execution",
                        "inProgress": "false"
                    ]
                )
            }
            return
        }
        sendRawResponse(fd: clientFD, status: box.status, statusText: box.statusText, body: box.data)
    }

    private struct ParsedHTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private func readHTTPRequest(fd: Int32) -> ParsedHTTPRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let maxHeaderBytes = 64 * 1024
        let maxBodyBytes = 1 * 1024 * 1024

        var headerEndRange: Range<Data.Index>?
        let delimiter = Data("\r\n\r\n".utf8)
        while headerEndRange == nil && buffer.count < maxHeaderBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            headerEndRange = buffer.range(of: delimiter)
        }
        guard let endRange = headerEndRange else { return nil }

        let headerData = buffer[..<endRange.lowerBound]
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1]).split(separator: "?").first.map(String.init) ?? "/"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let contentLength: Int
        if let rawCL = headers["content-length"] {
            guard let parsed = Int(rawCL), parsed >= 0, parsed <= maxBodyBytes else { return nil }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        var body = Data(buffer[endRange.upperBound...])
        while body.count < contentLength {
            let remaining = contentLength - body.count
            let n = Darwin.read(fd, &chunk, min(chunk.count, remaining))
            if n <= 0 { break }
            body.append(chunk, count: n)
        }
        guard body.count >= contentLength else { return nil }
        if body.count > contentLength {
            body = Data(body.prefix(contentLength))
        }
        return ParsedHTTPRequest(method: method, path: rawPath, headers: headers, body: body)
    }

    private func sendJSONResponse(fd: Int32, status: Int, statusText: String, body: [String: String]) {
        let data = (try? JSONEncoder().encode(body)) ?? Data("{}".utf8)
        sendRawResponse(fd: fd, status: status, statusText: statusText, body: data)
    }

    private func sendRawResponse(fd: Int32, status: Int, statusText: String, body: Data) {
        let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

// MARK: - Owner-Only Interactive Desktop Controller

/// Coordinates authenticated `owner_only` macOS Remote Desktop actions (`desktop_status`,
/// `desktop_screenshot`, `desktop_input`, `open_app`) and the loopback-only tunnel bridge.
///
/// Strictly enforces fail-closed policy:
/// - Any construction or action with `accessPolicy == .publicPool` throws `OwnerDesktopError.forbiddenInPublicPool`.
/// - Any action when `enabled == false` throws `OwnerDesktopError.desktopDisabled`.
actor OwnerDesktopController {
    let config: OwnerDesktopConfig
    private let backend: any OwnerDesktopBackend
    private var tunnel: OwnerDesktopLoopbackTunnel?
    private var relayAuthenticated: Bool = false
    private var vmBaseImageConfigured: Bool
    private var attachedVMDevices: [String: VMDeviceLockdownPlan] = [:]

    init(
        config: OwnerDesktopConfig,
        backend: any OwnerDesktopBackend = NativeMacOSDesktopBackend(),
        vmBaseImageConfigured: Bool = false
    ) throws {
        try config.validate()
        self.config = config
        self.backend = backend
        self.vmBaseImageConfigured = vmBaseImageConfigured
    }

    /// Starts the authenticated loopback-only (`127.0.0.1`) remote desktop tunnel.
    @discardableResult
    func startLoopbackTunnel(
        authToken: String,
        requestTimeoutSeconds: TimeInterval = OwnerDesktopLoopbackTunnel.defaultRequestTimeoutSeconds
    ) throws -> UInt16 {
        try ensureAllowed()
        if let existing = tunnel, existing.isRunning {
            return existing.boundPort
        }
        let created = try OwnerDesktopLoopbackTunnel(
            config: config,
            authToken: authToken,
            controller: self,
            requestTimeoutSeconds: requestTimeoutSeconds
        )
        let port = try created.start()
        self.tunnel = created
        return port
    }

    func stopLoopbackTunnel() {
        tunnel?.stop()
        tunnel = nil
    }

    func setRelayAuthenticated(_ authenticated: Bool) {
        relayAuthenticated = authenticated
    }

    /// Records the live device attachment plan for a running VM lease.
    func recordVMDevicesAttached(leaseId: String, plan: VMDeviceLockdownPlan) {
        attachedVMDevices[leaseId] = plan
    }

    /// Clears recorded device attachment state when a VM lease stops or is destroyed.
    func recordVMDevicesDetached(leaseId: String) {
        attachedVMDevices.removeValue(forKey: leaseId)
    }

    /// Clears all recorded VM device attachment state (e.g. during full worker cleanup).
    func clearAllAttachedVMDevices() {
        attachedVMDevices.removeAll()
    }

    func currentTunnelPort() -> UInt16? {
        guard let t = tunnel, t.isRunning else { return nil }
        return t.boundPort
    }

    /// Returns a live status snapshot for `desktop_status`.
    func status() -> OwnerDesktopStatus {
        let caps = backend.probeCapabilities()
        let vncLoopback = OwnerDesktopLoopbackTunnel.isLoopbackPortListening(config.vncLoopbackPort)
        let vzSupported: Bool
        #if canImport(Virtualization) && arch(arm64)
        vzSupported = true
        #else
        vzSupported = false
        #endif

        let note: String? = vmBaseImageConfigured
            ? nil
            : "No macOS guest .ipsw/.img base image configured yet; Virtualization.framework VMDeviceLockdownPlan attaches display + USB keyboard + pointer/trackpad under ownerInteractiveDesktop once a macOS base image is provisioned. Owner-only interactive desktop jobs execute over authenticated loopback tunnel."

        let displayAttached = attachedVMDevices.values.contains { $0.attachesGraphicsFramebuffer }
        let keyboardAttached = attachedVMDevices.values.contains { $0.attachesUSBKeyboard }
        let pointerAttached = attachedVMDevices.values.contains { $0.attachesPointingDevice }

        return OwnerDesktopStatus(
            enabled: config.enabled && config.accessPolicy == .ownerOnly,
            accessPolicy: config.accessPolicy.rawValue,
            backend: backend.backendName,
            bindHost: OwnerDesktopConfig.loopbackHost,
            tunnelPort: currentTunnelPort(),
            relayAuthenticated: relayAuthenticated,
            displayWidthPixels: caps.displayWidth,
            displayHeightPixels: caps.displayHeight,
            displayPixelsPerInch: config.displayPixelsPerInch,
            accessibilityTrusted: caps.accessibilityTrusted,
            screenCaptureAvailable: caps.screenCaptureAvailable,
            screenSharingListeningLoopback: vncLoopback,
            virtualizationSupported: vzSupported,
            vmInteractiveDesktopConfigured: config.enabled && config.accessPolicy == .ownerOnly,
            vmDisplayAttached: displayAttached,
            vmKeyboardAttached: keyboardAttached,
            vmPointerAttached: pointerAttached,
            vmBaseImageConfigured: vmBaseImageConfigured,
            vmGuestImageNote: note
        )
    }

    func captureScreenshot(
        format: String = "png",
        maxBytes: Int = NativeMacOSDesktopBackend.defaultMaxScreenshotBytes,
        expirationGate: OwnerDesktopRequestExpirationGate? = nil
    ) throws -> OwnerDesktopScreenshot {
        try ensureAllowed()
        try ensureNotExpired(expirationGate)
        return try backend.captureScreenshot(format: format, maxBytes: maxBytes)
    }

    func performInput(
        _ request: OwnerDesktopInputRequest,
        expirationGate: OwnerDesktopRequestExpirationGate? = nil
    ) throws -> OwnerDesktopInputResult {
        try ensureAllowed()
        try ensureNotExpired(expirationGate)
        return try backend.performInput(request)
    }

    func openApplication(
        _ request: OwnerDesktopOpenAppRequest,
        expirationGate: OwnerDesktopRequestExpirationGate? = nil
    ) throws -> OwnerDesktopOpenAppResult {
        try ensureAllowed()
        try ensureNotExpired(expirationGate)
        return try backend.openApplication(request)
    }

    /// Converts an `Encodable` result into `WorkerJSONValue` for uniform worker job completion.
    static func encodeJSONValue<T: Encodable>(_ value: T) throws -> WorkerJSONValue {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(WorkerJSONValue.self, from: data)
    }

    private func ensureNotExpired(_ expirationGate: OwnerDesktopRequestExpirationGate?) throws {
        if Task.isCancelled {
            throw OwnerDesktopError.requestTimedOut("Request task was cancelled before execution")
        }
        try expirationGate?.beginExecutionOrThrow()
    }

    private func ensureAllowed() throws {
        guard config.accessPolicy == .ownerOnly else {
            throw OwnerDesktopError.forbiddenInPublicPool(
                "Refusing desktop action under access_policy='\(config.accessPolicy.rawValue)'"
            )
        }
        guard config.enabled else {
            throw OwnerDesktopError.desktopDisabled(
                "Refusing desktop action because --enable-desktop is off"
            )
        }
    }
}
