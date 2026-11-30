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

    // MARK: Actions

    /// Boots the device. A device that is already booted counts as success.
    public static func boot(_ udid: String) async throws {
        try await run(["boot", udid], toleratingState: "Booted")
    }

    /// Shuts the device down. A device that is already shut down counts as success.
    public static func shutdown(_ udid: String) async throws {
        try await run(["shutdown", udid], toleratingState: "Shutdown")
    }

    /// Other tools boot and shut down simulators too, so by the time a command runs the
    /// device may already be where we wanted it. simctl reports that as a failure.
    private static func run(_ arguments: [String], toleratingState state: String) async throws {
        do {
            try await run(arguments)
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

    public static func delete(_ udid: String) async throws {
        try await run(["delete", udid])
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
    public static func run(_ arguments: [String], timeout: Duration = actionTimeout) async throws -> Data {
        try await runTool("/usr/bin/xcrun", ["simctl"] + arguments, timeout: timeout)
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
        var runtimes: [Runtime]?
        var devicetypes: [DeviceType]?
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

    private struct Runtime: Decodable {
        var identifier: String
        var name: String
    }

    private struct DeviceType: Decodable {
        var identifier: String
        var name: String
        var productFamily: String?
    }
}
