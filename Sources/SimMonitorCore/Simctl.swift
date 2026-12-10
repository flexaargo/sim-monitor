import Foundation

public struct SimctlError: LocalizedError, Sendable {
    public var command: String
    public var status: Int32
    public var message: String

    public var errorDescription: String? {
        message.isEmpty ? "`\(command)` failed with exit code \(status)." : message
    }
}

/// Thin wrapper around `xcrun simctl`.
public enum Simctl {
    // MARK: Listing

    public static func list() async throws -> [Simulator] {
        try parseList(try await run(["list", "-j"], timeout: listTimeout))
    }

    /// Lists the devices in another device set, such as the one `xcodebuild test` keeps its
    /// parallel-testing clones in. A set whose folder doesn't exist has no devices; simctl
    /// isn't asked, since it would create the folder.
    public static func list(in set: DeviceSet) async throws -> [Simulator] {
        guard let path = set.path else { return try await list() }
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        // The full list, not just devices, so clones get proper device type and runtime names.
        return try parseList(try await run(["list", "-j"], in: set, timeout: listTimeout))
    }

    public static func parseList(_ data: Data) throws -> [Simulator] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let list = try decoder.decode(ListOutput.self, from: data)

        let runtimeNames = Dictionary(
            (list.runtimes ?? []).map { ($0.identifier, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let deviceTypes = Dictionary(
            (list.devicetypes ?? []).map { ($0.identifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var result: [Simulator] = []
        for (runtimeID, devices) in list.devices {
            let runtimeName = runtimeNames[runtimeID] ?? fallbackRuntimeName(runtimeID)
            for device in devices {
                let typeID = device.deviceTypeIdentifier ?? ""
                let type = deviceTypes[typeID]
                result.append(Simulator(
                    udid: device.udid,
                    name: device.name,
                    state: .init(simctl: device.state),
                    isAvailable: device.isAvailable ?? true,
                    availabilityError: device.availabilityError,
                    runtimeIdentifier: runtimeID,
                    runtimeName: runtimeName,
                    deviceTypeName: type?.name ?? fallbackDeviceTypeName(typeID),
                    family: .init(productFamily: type?.productFamily, deviceTypeIdentifier: typeID),
                    dataPath: device.dataPath ?? "",
                    dataSize: device.dataPathSize ?? 0,
                    logPath: device.logPath,
                    lastUsedAt: device.lastUsedAt
                ))
            }
        }
        return result.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// "com.apple.CoreSimulator.SimRuntime.iOS-17-5" → "iOS 17.5"
    static func fallbackRuntimeName(_ identifier: String) -> String {
        let last = identifier.split(separator: ".").last.map(String.init) ?? identifier
        var parts = last.split(separator: "-").map(String.init)
        guard !parts.isEmpty else { return identifier }
        let platform = parts.removeFirst()
        let version = parts.prefix { Int($0) != nil }.joined(separator: ".")
        return version.isEmpty ? platform : "\(platform) \(version)"
    }

    /// "com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro" → "iPhone 15 Pro"
    static func fallbackDeviceTypeName(_ identifier: String) -> String {
        let last = identifier.split(separator: ".").last.map(String.init) ?? identifier
        return last.replacingOccurrences(of: "-", with: " ")
    }

    /// Installed runtimes, newest first within each platform, each with the device types it supports.
    public static func runtimes() async throws -> [Runtime] {
        try parseRuntimes(try await run(["list", "runtimes", "-j"], timeout: listTimeout))
    }

    public static func parseRuntimes(_ data: Data) throws -> [Runtime] {
        let list = try JSONDecoder().decode(RuntimesOutput.self, from: data)
        let runtimes = list.runtimes.map { runtime in
            Runtime(
                identifier: runtime.identifier,
                name: runtime.name,
                platform: runtime.platform ?? runtime.name.split(separator: " ").first.map(String.init) ?? "",
                version: runtime.version ?? "",
                buildVersion: runtime.buildversion ?? "",
                isAvailable: runtime.isAvailable ?? true,
                deviceTypes: (runtime.supportedDeviceTypes ?? []).map {
                    DeviceType(
                        identifier: $0.identifier,
                        name: $0.name,
                        family: .init(productFamily: $0.productFamily, deviceTypeIdentifier: $0.identifier)
                    )
                }
            )
        }
        return runtimes.sorted { a, b in
            if a.platform != b.platform {
                return platformOrder(a.platform) < platformOrder(b.platform)
            }
            switch a.version.compare(b.version, options: .numeric) {
            case .orderedDescending: return true
            case .orderedAscending: return false
            // A runtime made for one device can share a version with the general one.
            case .orderedSame: return a.deviceTypes.count > b.deviceTypes.count
            }
        }
    }

    /// iOS first, the way Xcode lists them.
    private static func platformOrder(_ platform: String) -> Int {
        ["iOS", "watchOS", "tvOS", "visionOS", "xrOS"].firstIndex(of: platform) ?? 99
    }

    // MARK: Actions

    /// Creates a simulator and returns its UDID.
    public static func create(name: String, deviceType: String, runtime: String) async throws -> String {
        let output = String(decoding: try await run(["create", name, deviceType, runtime]), as: UTF8.self)
        // The UDID is the last thing printed.
        return output.split(whereSeparator: \.isNewline).last
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    /// Boots the device. A device that is already booted counts as success.
    public static func boot(_ udid: String) async throws {
        try await run(["boot", udid], toleratingState: "Booted")
    }

    /// Shuts the device down. A device that is already shut down counts as success.
    public static func shutdown(_ udid: String, in set: DeviceSet = .default) async throws {
        try await run(["shutdown", udid], in: set, toleratingState: "Shutdown")
    }

    /// Other tools boot and shut down simulators too, so by the time a command runs the
    /// device may already be where we wanted it. simctl reports that as a failure.
    private static func run(_ arguments: [String], in set: DeviceSet = .default, toleratingState state: String) async throws {
        do {
            try await run(arguments, in: set)
        } catch let error as SimctlError where isAlreadyInState(state, message: error.message) {
            return
        }
    }

    /// Matches "Unable to boot device in current state: Booted".
    static func isAlreadyInState(_ state: String, message: String) -> Bool {
        message.localizedCaseInsensitiveContains("current state: \(state)")
    }

    public static func shutdownAll() async throws {
        try await run(["shutdown", "all"])
    }

    /// Wipes the device's contents and settings. The device must be shut down.
    public static func erase(_ udid: String) async throws {
        try await run(["erase", udid])
    }

    public static func delete(_ udid: String, in set: DeviceSet = .default) async throws {
        try await run(["delete", udid], in: set)
    }

    public static func deleteUnavailable() async throws {
        try await run(["delete", "unavailable"])
    }

    // MARK: Process plumbing

    /// Listing is quick. Anything slower than this means CoreSimulator is wedged.
    public static let listTimeout: Duration = .seconds(20)
    /// Booting a device for the first time after an OS update can take minutes.
    public static let actionTimeout: Duration = .seconds(180)

    @discardableResult
    public static func run(_ arguments: [String], in set: DeviceSet = .default, timeout: Duration = actionTimeout) async throws -> Data {
        try await runTool("/usr/bin/xcrun", ["simctl"] + set.arguments + arguments, timeout: timeout)
    }

    /// Runs a tool and returns what it printed. Gives up and kills it after `timeout`,
    /// so a stuck tool can never leave the caller waiting forever.
    @discardableResult
    public static func runTool(_ path: String, _ arguments: [String], timeout: Duration = actionTimeout) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try runBlocking(path, arguments, timeout: timeout) })
            }
        }
    }

    private static func runBlocking(_ path: String, _ arguments: [String], timeout: Duration) throws -> Data {
        // Output goes to files rather than pipes. Reading a pipe to its end waits for every
        // process holding it, including anything the tool left running in the background.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimMonitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = directory.appendingPathComponent("stdout")
        let errorURL = directory.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        FileManager.default.createFile(atPath: errorURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: outputURL)
        let errors = try FileHandle(forWritingTo: errorURL)
        defer {
            try? output.close()
            try? errors.close()
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        let command = ([(path as NSString).lastPathComponent] + arguments).joined(separator: " ")
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        if exited.wait(timeout: .now() + seconds) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                exited.wait()
            }
            throw SimctlError(
                command: command, status: -1,
                message: "`\(command)` didn't finish within \(timeout.formatted(.units(allowed: [.minutes, .seconds, .milliseconds], width: .wide))) and was stopped."
            )
        }

        guard process.terminationStatus == 0 else {
            let message = String(decoding: (try? Data(contentsOf: errorURL)) ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw SimctlError(command: command, status: process.terminationStatus, message: message)
        }
        return try Data(contentsOf: outputURL)
    }

    // MARK: JSON shapes

    private struct ListOutput: Decodable {
        var devices: [String: [Device]]
        var runtimes: [RuntimeJSON]?
        var devicetypes: [DeviceTypeJSON]?
    }

    private struct Device: Decodable {
        var udid: String
        var name: String
        var state: String
        var isAvailable: Bool?
        var availabilityError: String?
        var deviceTypeIdentifier: String?
        var dataPath: String?
        var dataPathSize: Int64?
        var logPath: String?
        var lastUsedAt: Date?
    }

    private struct RuntimeJSON: Decodable {
        var identifier: String
        var name: String
    }

    private struct RuntimesOutput: Decodable {
        var runtimes: [RuntimeEntry]
    }

    private struct RuntimeEntry: Decodable {
        var identifier: String
        var name: String
        var platform: String?
        var version: String?
        var buildversion: String?
        var isAvailable: Bool?
        var supportedDeviceTypes: [DeviceTypeJSON]?
    }

    private struct DeviceTypeJSON: Decodable {
        var identifier: String
        var name: String
        var productFamily: String?
    }
}
