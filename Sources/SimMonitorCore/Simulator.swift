import Foundation

/// One simulator device as reported by `simctl list`.
public struct Simulator: Identifiable, Hashable, Sendable {
    public enum State: String, Sendable {
        case booted = "Booted"
        case shutdown = "Shutdown"
        case booting = "Booting"
        case shuttingDown = "Shutting Down"
        case creating = "Creating"
        case unknown

        public init(simctl value: String) {
            self = State(rawValue: value) ?? .unknown
        }
    }

    public enum Family: String, Sendable {
        case iPhone, iPad, watch, tv, vision, other

        public init(productFamily: String?, deviceTypeIdentifier: String) {
            let hint = (productFamily ?? deviceTypeIdentifier).lowercased()
            if hint.contains("iphone") { self = .iPhone }
            else if hint.contains("ipad") { self = .iPad }
            else if hint.contains("watch") { self = .watch }
            else if hint.contains("tv") { self = .tv }
            else if hint.contains("vision") || hint.contains("reality") { self = .vision }
            else { self = .other }
        }
    }

    public var udid: String
    public var name: String
    public var state: State
    public var isAvailable: Bool
    public var availabilityError: String?
    public var runtimeIdentifier: String
    public var runtimeName: String
    public var deviceTypeName: String
    public var family: Family
    /// The device's `data` directory.
    public var dataPath: String
    public var dataSize: Int64
    public var logPath: String?
    public var lastUsedAt: Date?

    public init(
        udid: String, name: String, state: State, isAvailable: Bool = true, availabilityError: String? = nil,
        runtimeIdentifier: String, runtimeName: String, deviceTypeName: String, family: Family,
        dataPath: String, dataSize: Int64, logPath: String? = nil, lastUsedAt: Date? = nil
    ) {
        self.udid = udid
        self.name = name
        self.state = state
        self.isAvailable = isAvailable
        self.availabilityError = availabilityError
        self.runtimeIdentifier = runtimeIdentifier
        self.runtimeName = runtimeName
        self.deviceTypeName = deviceTypeName
        self.family = family
        self.dataPath = dataPath
        self.dataSize = dataSize
        self.logPath = logPath
        self.lastUsedAt = lastUsedAt
    }

    public var id: String { udid }

    /// The device's root directory (the parent of `data`), which is what you'd want to open in Finder.
    public var devicePath: String {
        (dataPath as NSString).deletingLastPathComponent
    }

    public var isRunning: Bool {
        state == .booted || state == .booting || state == .shuttingDown
    }

    /// For a parallel-testing clone named "Clone 2 of iPhone 18 Pro", the device it was
    /// cloned from ("iPhone 18 Pro") and its number (2).
    public var cloneOrigin: (number: Int, source: String)? {
        Self.cloneOrigin(ofName: name)
    }

    /// Whether a parallel-testing clone may belong to a test that's running. A booted one
    /// does. So may a shut-down one made from the same device as a booted one: xcodebuild
    /// clones all its workers first and boots them one by one.
    public func isCloneInUse(among clones: [Simulator]) -> Bool {
        guard state == .shutdown else { return true }
        guard let source = cloneOrigin?.source else { return false }
        return clones.contains { $0.isRunning && $0.cloneOrigin?.source == source }
    }

    static func cloneOrigin(ofName name: String) -> (number: Int, source: String)? {
        guard let match = name.wholeMatch(of: /Clone (\d+) of (.+)/),
              let number = Int(match.1) else { return nil }
        let source = match.2.trimmingCharacters(in: .whitespaces)
        return source.isEmpty ? nil : (number, source)
    }
}

/// A folder of simulators that simctl manages separately from the usual one. Every simctl
/// command for one of its devices has to name it.
public struct DeviceSet: Hashable, Sendable {
    /// nil for the default set in ~/Library/Developer/CoreSimulator/Devices.
    public var path: String?

    public init(path: String?) {
        self.path = path
    }

    public static let `default` = DeviceSet(path: nil)

    /// Where `xcodebuild test` keeps the clones it makes for parallel testing.
    public static let testClones = DeviceSet(
        path: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/XCTestDevices", isDirectory: true).path
    )

    /// Goes between `simctl` and the subcommand.
    var arguments: [String] {
        path.map { ["--set", $0] } ?? []
    }
}

/// CPU and memory used by every process inside one booted simulator.
public struct ResourceUsage: Hashable, Sendable {
    /// Percent of one core, like Activity Monitor (can exceed 100).
    public var cpuPercent: Double
    /// Sum of physical footprints, in bytes.
    public var memoryBytes: UInt64
    public var processCount: Int

    public init(cpuPercent: Double = 0, memoryBytes: UInt64 = 0, processCount: Int = 0) {
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.processCount = processCount
    }

    public static func + (a: ResourceUsage, b: ResourceUsage) -> ResourceUsage {
        ResourceUsage(
            cpuPercent: a.cpuPercent + b.cpuPercent,
            memoryBytes: a.memoryBytes + b.memoryBytes,
            processCount: a.processCount + b.processCount
        )
    }
}

/// A kind of device a simulator can be made from, such as "iPhone 18 Pro".
public struct DeviceType: Identifiable, Hashable, Sendable {
    public var identifier: String
    public var name: String
    public var family: Simulator.Family

    public init(identifier: String, name: String, family: Simulator.Family) {
        self.identifier = identifier
        self.name = name
        self.family = family
    }

    public var id: String { identifier }
}

/// An installed OS a simulator can run, such as "iOS 27.2", with the device types it supports.
public struct Runtime: Identifiable, Hashable, Sendable {
    public var identifier: String
    public var name: String
    public var platform: String
    public var version: String
    public var buildVersion: String
    public var isAvailable: Bool
    public var deviceTypes: [DeviceType]

    public init(
        identifier: String, name: String, platform: String, version: String, buildVersion: String,
        isAvailable: Bool = true, deviceTypes: [DeviceType]
    ) {
        self.identifier = identifier
        self.name = name
        self.platform = platform
        self.version = version
        self.buildVersion = buildVersion
        self.isAvailable = isAvailable
        self.deviceTypes = deviceTypes
    }

    public var id: String { identifier }
}
