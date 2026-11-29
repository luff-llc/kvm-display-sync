import Foundation
import CoreGraphics

/// What we knew about the display right before disabling it, so connect() can put it back.
/// Disabled displays vanish from the online display list, so this has to live on disk.
struct DisabledDisplay: Codable, Equatable {
    var id: CGDirectDisplayID
    var wasMain: Bool
    var originX: Int32
    var originY: Int32
    /// Where the built-in display sat relative to the external one, so the arrangement survives.
    var builtinOriginX: Int32
    var builtinOriginY: Int32

    func matches(external: DisplayInfo, builtin: DisplayInfo) -> Bool {
        external.isMain == wasMain
            && Int32(external.bounds.origin.x) == originX
            && Int32(external.bounds.origin.y) == originY
            && Int32(builtin.bounds.origin.x) == builtinOriginX
            && Int32(builtin.bounds.origin.y) == builtinOriginY
    }
}

/// Persist the last extended layout even when the monitor vanishes before USB detach is processed.
struct MirrorLayout: Codable, Equatable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    let arrangement: DisabledDisplay
    var restorePending: Bool

    init(external: DisplayInfo, arrangement: DisabledDisplay, restorePending: Bool) {
        vendor = external.vendor
        model = external.model
        serial = external.serial
        self.arrangement = arrangement
        self.restorePending = restorePending
    }

    init?(external: DisplayInfo, builtin: DisplayInfo) {
        guard Self.isExtended(external: external, builtin: builtin) else { return nil }
        let arrangement = DisabledDisplay(
            id: external.id, wasMain: external.isMain,
            originX: Int32(external.bounds.minX), originY: Int32(external.bounds.minY),
            builtinOriginX: Int32(builtin.bounds.minX), builtinOriginY: Int32(builtin.bounds.minY))
        self.init(external: external, arrangement: arrangement, restorePending: false)
    }

    static func isExtended(external: DisplayInfo, builtin: DisplayInfo) -> Bool {
        external.isActive && builtin.isActive
            && external.mirrorOf == kCGNullDirectDisplay && builtin.mirrorOf == kCGNullDirectDisplay
            && !external.bounds.intersects(builtin.bounds)
    }

    func belongs(to external: DisplayInfo) -> Bool {
        vendor == external.vendor && model == external.model && serial == external.serial
            && (serial != 0 || arrangement.id == external.id)
    }
}

enum State {
    private static var directory: String {
        NSString(string: "~/Library/Application Support/kvm-display-sync").expandingTildeInPath
    }

    private static var path: String { directory + "/disabled-display.json" }

    private static var mirrorPath: URL { URL(fileURLWithPath: directory + "/mirror-layout.json") }

    static var mirrorLayout: MirrorLayout? {
        guard let data = try? Data(contentsOf: mirrorPath) else { return nil }
        return try? JSONDecoder().decode(MirrorLayout.self, from: data)
    }

    static func saveMirrorLayout(_ layout: MirrorLayout) throws {
        guard layout != mirrorLayout else { return }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(layout).write(to: mirrorPath, options: .atomic)
    }

    static var disabled: DisabledDisplay? {
        get {
            guard let data = FileManager.default.contents(atPath: path) else { return nil }
            return try? JSONDecoder().decode(DisabledDisplay.self, from: data)
        }
        set {
            let fm = FileManager.default
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                try? fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
                fm.createFile(atPath: path, contents: data)
            } else if fm.fileExists(atPath: path) {
                try? fm.removeItem(atPath: path)
            }
        }
    }
}
