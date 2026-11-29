import Foundation
import CoreGraphics

/// Something that can take the external display out of, and back into, the macOS display layout.
protocol Actuator {
    var name: String { get }
    /// KVM is on the Mac: make the display usable again.
    func connect() throws
    /// KVM is away: make macOS stop treating the display as usable desktop space.
    func disconnect() throws
    /// What the display is doing right now, read from the system: true = connected, false = disconnected,
    /// nil = this actuator cannot tell (the daemon then falls back to remembering what it last applied).
    func isConnected() -> Bool?
    func observeSynchronizedState(connected: Bool) throws
    func needsRecovery() -> Bool
}

extension Actuator {
    func isConnected() -> Bool? { nil }
    func observeSynchronizedState(connected: Bool) throws {}
    func needsRecovery() -> Bool { false }
}

enum ActuatorError: Error, CustomStringConvertible {
    case externalDisplayNotFound
    case builtinDisplayNotFound
    case cg(String, CGError)
    case privateSymbolMissing(String)
    case commandFailed(String, Int32, String)
    case notConfigured(String)

    var description: String {
        switch self {
        case .externalDisplayNotFound: return "external display not found in the online display list"
        case .builtinDisplayNotFound: return "built-in display not found"
        case let .cg(what, err): return "\(what) failed: \(err.label)"
        case let .privateSymbolMissing(sym): return "private symbol \(sym) not available on this macOS"
        case let .commandFailed(cmd, code, out): return "command exited \(code): \(cmd)\n\(out)"
        case let .notConfigured(what): return what
        }
    }
}

struct DisplaySelector {
    let vendor: UInt32?
    let model: UInt32?
    let serial: UInt32?

    init(vendor: UInt32?, model: UInt32?, serial: UInt32? = nil) {
        self.vendor = vendor; self.model = model; self.serial = serial
    }

    func external() throws -> DisplayInfo {
        guard let d = Displays.external(vendor: vendor, model: model, serial: serial) else {
            throw ActuatorError.externalDisplayNotFound
        }
        return d
    }
}

// MARK: - Disable (private CoreGraphics API)

/// Uses the private `CGSConfigureDisplayEnabled` to remove the display from the layout entirely.
/// This is what the old DisableMonitor utility used. It is undocumented; `test off`/`test on`
/// verifies it on the current macOS before trusting it in the daemon.
final class DisableActuator: Actuator {
    let name = "disable"
    private typealias ConfigureEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private let configureEnabled: ConfigureEnabledFn
    private let selector: DisplaySelector

    init(selector: DisplaySelector) throws {
        self.selector = selector
        let symbol = "CGSConfigureDisplayEnabled"
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW),
              let ptr = dlsym(handle, symbol) else {
            throw ActuatorError.privateSymbolMissing(symbol)
        }
        configureEnabled = unsafeBitCast(ptr, to: ConfigureEnabledFn.self)
    }

    func disconnect() throws {
        guard let ext = Displays.external(vendor: selector.vendor, model: selector.model, serial: selector.serial) else {
            if State.disabled != nil {
                Log.info("display not in online list and a disabled record exists; treating as already disabled")
                return
            }
            throw ActuatorError.externalDisplayNotFound
        }
        if !ext.isActive {
            Log.info("display \(ext.id) already inactive; nothing to do")
            return
        }
        let builtin = Displays.builtin()
        let record = DisabledDisplay(
            id: ext.id, wasMain: ext.isMain,
            originX: Int32(ext.bounds.origin.x), originY: Int32(ext.bounds.origin.y),
            builtinOriginX: Int32(builtin?.bounds.origin.x ?? 0), builtinOriginY: Int32(builtin?.bounds.origin.y ?? 0))

        try displayTransaction("disable display \(ext.id)") { config in
            // If the external is main, hand main over to the built-in first so the menu bar has a home.
            if ext.isMain, let builtin {
                let err = CGConfigureDisplayOrigin(config, builtin.id, 0, 0)
                guard err == .success else { throw ActuatorError.cg("CGConfigureDisplayOrigin(builtin)", err) }
            }
            let err = configureEnabled(config, ext.id, false)
            guard err == .success else { throw ActuatorError.cg("CGSConfigureDisplayEnabled(false)", err) }
        }
        // A disabled display drops out of CGGetOnlineDisplayList, so remember it for connect().
        State.disabled = record
    }

    func connect() throws {
        if let ext = Displays.external(vendor: selector.vendor, model: selector.model, serial: selector.serial), ext.isActive {
            Log.info("display \(ext.id) already active; nothing to do")
            State.disabled = nil
            return
        }
        let record = State.disabled
        let id: CGDirectDisplayID
        if let ext = Displays.external(vendor: selector.vendor, model: selector.model, serial: selector.serial) {
            id = ext.id
        } else if let record {
            id = record.id
            Log.debug("display not in online list; using remembered ID \(id)")
        } else {
            throw ActuatorError.externalDisplayNotFound
        }
        try displayTransaction("enable display \(id)") { config in
            let err = configureEnabled(config, id, true)
            guard err == .success else { throw ActuatorError.cg("CGSConfigureDisplayEnabled(true)", err) }
        }
        // Verify it actually came back; the private call can report success without effect.
        Thread.sleep(forTimeInterval: 0.5)
        guard let ext = Displays.external(vendor: selector.vendor, model: selector.model, serial: selector.serial), ext.isActive else {
            throw ActuatorError.cg("display \(id) still not active after enable", .failure)
        }
        if let record {
            restoreArrangement(ext: ext, record: record)
        }
        State.disabled = nil
    }

    func isConnected() -> Bool? {
        guard let ext = Displays.external(vendor: selector.vendor, model: selector.model, serial: selector.serial) else { return false }
        return ext.isActive
    }
}

// MARK: - Mirror (public API)

/// Public-API fallback: mirror the external onto the built-in display so there is only one logical
/// screen. The monitor still receives a signal, but windows and the cursor can no longer get lost on it.
final class MirrorActuator: Actuator {
    let name = "mirror"
    private let selector: DisplaySelector

    init(selector: DisplaySelector) {
        self.selector = selector
    }

    func observeSynchronizedState(connected: Bool) throws {
        if connected {
            if let external = try? selector.external(), let builtin = Displays.builtin(),
               let layout = MirrorLayout(external: external, builtin: builtin) {
                try State.saveMirrorLayout(layout)
            }
        } else if var saved = State.mirrorLayout, !saved.restorePending {
            saved.restorePending = true
            try State.saveMirrorLayout(saved)
        }
    }

    func disconnect() throws {
        guard let external = try? selector.external() else {
            try observeSynchronizedState(connected: false)
            return
        }
        guard let builtin = Displays.builtin() else { throw ActuatorError.builtinDisplayNotFound }
        // Prefer the last settled layout, captured before the USB switch began.
        if var layout = savedLayout(for: external) ?? MirrorLayout(external: external, builtin: builtin) {
            layout.restorePending = true
            try State.saveMirrorLayout(layout)
        }
        guard external.mirrorOf != builtin.id else { return }
        try configure("mirror \(external.id) onto \(builtin.id)") { config in
            CGConfigureDisplayMirrorOfDisplay(config, external.id, builtin.id)
        }
    }

    func connect() throws {
        let external = try selector.external()
        let wasMirrored = external.mirrorOf != kCGNullDirectDisplay
        let saved = savedLayout(for: external)
        let legacy = State.disabled.flatMap { $0.id == external.id ? $0 : nil }
        let arrangement = saved?.arrangement ?? legacy

        if wasMirrored {
            if let arrangement, saved?.restorePending != true {
                try State.saveMirrorLayout(MirrorLayout(external: external, arrangement: arrangement, restorePending: true))
            }
            try configure("unmirror \(external.id)") { config in
                CGConfigureDisplayMirrorOfDisplay(config, external.id, kCGNullDirectDisplay)
            }
        }

        if let arrangement, wasMirrored || saved?.restorePending == true || legacy != nil {
            let fresh = try selector.external()
            guard let builtin = Displays.builtin() else { throw ActuatorError.builtinDisplayNotFound }
            guard MirrorLayout.isExtended(external: fresh, builtin: builtin) else {
                throw ActuatorError.cg("waiting for extended display layout", .cannotComplete)
            }
            if !arrangement.matches(external: fresh, builtin: builtin) {
                try applyArrangement(ext: fresh, builtin: builtin, record: arrangement)
                guard let restoredExternal = try? selector.external(), let restoredBuiltin = Displays.builtin(),
                      MirrorLayout.isExtended(external: restoredExternal, builtin: restoredBuiltin),
                      arrangement.matches(external: restoredExternal, builtin: restoredBuiltin) else {
                    throw ActuatorError.cg("waiting for saved display positions", .cannotComplete)
                }
            }
            try State.saveMirrorLayout(MirrorLayout(external: fresh, arrangement: arrangement, restorePending: false))
            if legacy != nil { State.disabled = nil }
        } else {
            try observeSynchronizedState(connected: true)
        }
    }

    func isConnected() -> Bool? {
        guard let external = try? selector.external() else { return false }
        return external.isActive && external.mirrorOf == kCGNullDirectDisplay
    }

    func needsRecovery() -> Bool {
        guard let external = try? selector.external() else { return false }
        return savedLayout(for: external)?.restorePending == true || State.disabled?.id == external.id
    }

    private func savedLayout(for external: DisplayInfo) -> MirrorLayout? {
        guard let saved = State.mirrorLayout, saved.belongs(to: external) else { return nil }
        return saved
    }

    private func configure(_ label: String, _ body: (CGDisplayConfigRef) -> CGError) throws {
        try displayTransaction(label) { config in
            let err = body(config)
            guard err == .success else { throw ActuatorError.cg(label, err) }
        }
    }
}

// MARK: - Shell command

/// Runs user-supplied shell commands. Lets the daemon drive anything, including BetterDisplay's CLI.
final class CommandActuator: Actuator {
    let name = "command"
    private let onConnect: String?
    private let onDisconnect: String?

    init(onConnect: String?, onDisconnect: String?) {
        self.onConnect = onConnect
        self.onDisconnect = onDisconnect
    }

    func connect() throws {
        guard let cmd = onConnect else { throw ActuatorError.notConfigured("--on-connect not set") }
        try Shell.run(cmd)
    }

    func disconnect() throws {
        guard let cmd = onDisconnect else { throw ActuatorError.notConfigured("--on-disconnect not set") }
        try Shell.run(cmd)
    }
}

// MARK: - BetterDisplay CLI

/// Drives BetterDisplay's built-in CLI. Requires BetterDisplay Pro with
/// "Enable connect/disconnect option for displays" turned on.
final class BetterDisplayActuator: Actuator {
    let name = "betterdisplay"
    private let displayName: String
    private let binary = "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"

    init(displayName: String) {
        self.displayName = displayName
    }

    func connect() throws { try set("on") }
    func disconnect() throws { try set("off") }

    private func set(_ value: String) throws {
        let cmd = "\"\(binary)\" set --name=\(displayName) --connected=\(value)"
        let out = try Shell.capture(cmd, timeout: 10)
        if out.contains("Failed") {
            throw ActuatorError.commandFailed(cmd, 0, out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        Log.info("betterdisplay connected=\(value): \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
    }
}

// MARK: - Shared display configuration helpers

/// Puts the external and built-in displays back where they were, including main status.
/// Best effort: a failure here leaves the display usable, just arranged by macOS's defaults.
func restoreArrangement(ext: DisplayInfo, record: DisabledDisplay) {
    guard let builtin = Displays.builtin() else { return }
    let alreadyRight = record.matches(external: ext, builtin: builtin)
    if alreadyRight { return }
    do {
        try applyArrangement(ext: ext, builtin: builtin, record: record)
    } catch {
        Log.error("arrangement restore failed (display is still usable): \(error)")
    }
}

private func applyArrangement(ext: DisplayInfo, builtin: DisplayInfo, record: DisabledDisplay) throws {
    try displayTransaction("restore arrangement (external main=\(record.wasMain))") { config in
        let external = (ext.id, record.originX, record.originY)
        let internalDisplay = (builtin.id, record.builtinOriginX, record.builtinOriginY)
        // Quartz designates the display at (0,0) as primary.
        let positions = record.wasMain ? [external, internalDisplay] : [internalDisplay, external]
        for (id, x, y) in positions {
            let error = CGConfigureDisplayOrigin(config, id, x, y)
            guard error == .success else { throw ActuatorError.cg("CGConfigureDisplayOrigin(\(id))", error) }
        }
    }
}

/// Runs a CoreGraphics display configuration transaction, cancelling on any thrown error.
func displayTransaction(_ label: String, _ body: (CGDisplayConfigRef) throws -> Void) throws {
    var config: CGDisplayConfigRef?
    let begin = CGBeginDisplayConfiguration(&config)
    guard begin == .success, let config else { throw ActuatorError.cg("CGBeginDisplayConfiguration", begin) }
    do {
        try body(config)
    } catch {
        CGCancelDisplayConfiguration(config)
        throw error
    }
    let complete = CGCompleteDisplayConfiguration(config, .forSession)
    guard complete == .success else { throw ActuatorError.cg("CGCompleteDisplayConfiguration(\(label))", complete) }
    Log.info("\(label): ok")
}

// MARK: - Shell helper

enum Shell {
    static func run(_ command: String) throws {
        let out = try capture(command, timeout: 30)
        Log.debug("command output: \(out)")
    }

    static func capture(_ command: String, timeout: TimeInterval) throws -> String {
        try ProcessOutput.capture("/bin/sh", ["-c", command], timeout: timeout)
    }
}
