import Foundation
import Testing
@testable import SimMonitorCore

@Test func parsesSimctlList() throws {
    let json = """
    {
      "devicetypes": [
        {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", "name": "iPhone 18 Pro", "productFamily": "iPhone"}
      ],
      "runtimes": [
        {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "name": "iOS 27.2"}
      ],
      "devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
          {
            "dataPath": "/Users/me/Library/Developer/CoreSimulator/Devices/AAAA/data",
            "dataPathSize": 1024,
            "udid": "AAAA",
            "lastUsedAt": "2026-11-12T23:07:14Z",
            "isAvailable": true,
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
            "state": "Booted",
            "name": "Work phone"
          }
        ],
        "com.apple.CoreSimulator.SimRuntime.watchOS-9-4": [
          {
            "udid": "BBBB",
            "isAvailable": false,
            "availabilityError": "runtime profile not found",
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-8-45mm",
            "state": "Shutdown",
            "name": "Old watch"
          }
        ]
      }
    }
    """
    let sims = try Simctl.parseList(Data(json.utf8))
    #expect(sims.count == 2)

    let phone = try #require(sims.first { $0.udid == "AAAA" })
    #expect(phone.state == .booted)
    #expect(phone.isRunning)
    #expect(phone.runtimeName == "iOS 27.2")
    #expect(phone.deviceTypeName == "iPhone 18 Pro")
    #expect(phone.family == .iPhone)
    #expect(phone.dataSize == 1024)
    #expect(phone.devicePath == "/Users/me/Library/Developer/CoreSimulator/Devices/AAAA")
    #expect(phone.lastUsedAt != nil)

    let watch = try #require(sims.first { $0.udid == "BBBB" })
    #expect(!watch.isAvailable)
    #expect(watch.runtimeName == "watchOS 9.4")
    #expect(watch.deviceTypeName == "Apple Watch Series 8 45mm")
    #expect(watch.family == .watch)
}

@Test func extractsUDIDFromLaunchdArguments() {
    let args = "launchd_sim /Users/me/Library/Developer/CoreSimulator/Devices/a7ddad07-460a-436f-8579-52080559dec2/data/var/run/launchd_bootstrap.plist"
    #expect(ProcessSampler.udid(inLaunchdArguments: args) == "A7DDAD07-460A-436F-8579-52080559DEC2")
    #expect(ProcessSampler.udid(inLaunchdArguments: "launchd_sim") == nil)
}

/// Exercises the real `simctl` and process table. Creates and removes its own device so it
/// never touches simulators that are already on the machine.
@Test func lifecycleAgainstRealSimctl() async throws {
    let runtimes = try await Simctl.runtimes()
    guard let runtime = runtimes.first(where: { $0.isAvailable && $0.deviceTypes.contains { $0.family == .iPhone } }),
          let deviceType = runtime.deviceTypes.first(where: { $0.family == .iPhone }) else { return }

    let name = "SimMonitor Test \(UUID().uuidString.prefix(6))"
    let udid = try await Simctl.create(name: name, deviceType: deviceType.identifier, runtime: runtime.identifier)

    do {
        #expect(try await Simctl.list().first { $0.udid == udid }?.name == name)
        var sampler = ProcessSampler()
        #expect(sampler.sample()[udid] == nil)

        try await Simctl.boot(udid)
        #expect(try await Simctl.list().first { $0.udid == udid }?.state == .booted)

        _ = sampler.sample()
        try await Task.sleep(for: .seconds(2))
        let usage = try #require(sampler.sample()[udid])
        #expect(usage.processCount > 1)
        #expect(usage.memoryBytes > 10_000_000)
        #expect(usage.cpuPercent >= 0)

        // Repeating an action that already took effect isn't an error.
        try await Simctl.boot(udid)

        try await Simctl.shutdown(udid)
        #expect(try await Simctl.list().first { $0.udid == udid }?.state == .shutdown)
        try await Simctl.shutdown(udid)
        #expect(sampler.sample()[udid] == nil)

        try await Simctl.erase(udid)
        try await Simctl.delete(udid)
        #expect(try await Simctl.list().contains { $0.udid == udid } == false)
    } catch {
        try? await Simctl.delete(udid)
        throw error
    }
}

@Test func recognizesDevicesAlreadyInTheWantedState() {
    let message = """
        An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=405):
        Unable to shutdown device in current state: Shutdown
        """
    #expect(Simctl.isAlreadyInState("Shutdown", message: message))
    #expect(!Simctl.isAlreadyInState("Booted", message: message))
    #expect(!Simctl.isAlreadyInState("Shutdown", message: "Invalid device: 1234"))
}

@Test func stopsToolsThatTakeTooLong() async throws {
    let start = ContinuousClock.now
    await #expect(throws: SimctlError.self) {
        try await Simctl.runTool("/bin/sleep", ["30"], timeout: .milliseconds(300))
    }
    #expect(ContinuousClock.now - start < .seconds(5))
}

/// A tool that leaves something running in the background must not hold up its caller.
@Test func returnsWhenAToolLeavesABackgroundProcessBehind() async throws {
    let start = ContinuousClock.now
    let output = try await Simctl.runTool("/bin/sh", ["-c", "sleep 20 & echo done"], timeout: .seconds(10))
    #expect(String(decoding: output, as: UTF8.self) == "done\n")
    #expect(ContinuousClock.now - start < .seconds(5))
}

@Test func reportsWhatAFailingToolPrinted() async throws {
    do {
        try await Simctl.runTool("/bin/sh", ["-c", "echo nope >&2; exit 3"])
        Issue.record("expected a failure")
    } catch let error as SimctlError {
        #expect(error.status == 3)
        #expect(error.message == "nope")
    }
}

@Test func parsesRuntimes() throws {
    let json = """
    {
      "runtimes": [
        {
          "identifier": "com.apple.CoreSimulator.SimRuntime.watchOS-27-0", "name": "watchOS 27.0",
          "platform": "watchOS", "version": "27.0", "buildversion": "24R1", "isAvailable": true,
          "supportedDeviceTypes": [
            {"identifier": "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Ultra-3", "name": "Apple Watch Ultra 3", "productFamily": "Apple Watch"}
          ]
        },
        {
          "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-9-3", "name": "iOS 9.3",
          "platform": "iOS", "version": "9.3", "buildversion": "13E233", "isAvailable": false
        },
        {
          "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-2", "name": "iOS 27.2",
          "platform": "iOS", "version": "27.2", "buildversion": "24B8117", "isAvailable": true,
          "supportedDeviceTypes": [
            {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", "name": "iPhone 18 Pro", "productFamily": "iPhone"},
            {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11", "name": "iPad Air 11-inch", "productFamily": "iPad"}
          ]
        }
      ]
    }
    """
    let runtimes = try Simctl.parseRuntimes(Data(json.utf8))
    // iOS first, newest first (numerically, so 27.2 sorts above 9.3).
    #expect(runtimes.map(\.name) == ["iOS 27.2", "iOS 9.3", "watchOS 27.0"])
    #expect(runtimes[0].deviceTypes.map(\.family) == [.iPhone, .iPad])
    #expect(runtimes[1].isAvailable == false)
    #expect(runtimes[1].deviceTypes.isEmpty)
    #expect(runtimes[2].deviceTypes.first?.family == .watch)
}

@Test func parsesTheRealRuntimeList() async throws {
    let runtimes = try await Simctl.runtimes()
    #expect(runtimes.allSatisfy { !$0.identifier.isEmpty && !$0.platform.isEmpty })
}

// MARK: - Test clones

/// `simctl --set ~/Library/Developer/XCTestDevices list devices -j` has only `devices`:
/// no runtimes or device types to look names up in.
@Test func parsesTheTestCloneSet() throws {
    let json = """
    {
      "devices" : {
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2" : [
          {
            "dataPath" : "/Users/me/Library/Developer/XCTestDevices/CCCC/data",
            "dataPathSize" : 4096,
            "logPath" : "/Users/me/Library/Logs/CoreSimulator/CCCC",
            "udid" : "CCCC",
            "isAvailable" : true,
            "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
            "state" : "Booted",
            "name" : "Clone 2 of Anvil Tests"
          },
          {
            "dataPath" : "/Users/me/Library/Developer/XCTestDevices/DDDD/data",
            "udid" : "DDDD",
            "isAvailable" : true,
            "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11",
            "state" : "Shutdown",
            "name" : "Clone 10 of agent-t3-1234-tests"
          }
        ],
        "com.apple.CoreSimulator.SimRuntime.watchOS-27-2" : [],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4" : []
      }
    }
    """
    let clones = try Simctl.parseList(Data(json.utf8))
    #expect(clones.map(\.udid) == ["CCCC", "DDDD"])

    let booted = clones[0]
    #expect(booted.state == .booted)
    #expect(booted.isRunning)
    #expect(booted.runtimeName == "iOS 27.2")
    #expect(booted.deviceTypeName == "iPhone 18 Pro")
    #expect(booted.family == .iPhone)
    #expect(booted.devicePath == "/Users/me/Library/Developer/XCTestDevices/CCCC")
    #expect(booted.cloneOrigin?.number == 2)
    #expect(booted.cloneOrigin?.source == "Anvil Tests")

    let shutDown = clones[1]
    #expect(shutDown.state == .shutdown)
    #expect(!shutDown.isRunning)
    #expect(shutDown.family == .iPad)
    #expect(shutDown.cloneOrigin?.number == 10)
    #expect(shutDown.cloneOrigin?.source == "agent-t3-1234-tests")
}

@Test func readsWhereACloneCameFrom() {
    #expect(Simulator.cloneOrigin(ofName: "Clone 1 of iPhone 18 Pro")?.source == "iPhone 18 Pro")
    #expect(Simulator.cloneOrigin(ofName: "Clone 3 of Clone 1 of X")?.source == "Clone 1 of X")
    #expect(Simulator.cloneOrigin(ofName: "iPhone 18 Pro") == nil)
    #expect(Simulator.cloneOrigin(ofName: "Clone of iPhone") == nil)
    #expect(Simulator.cloneOrigin(ofName: "My Clone 2 of X") == nil)
}

@Test func namesTheDeviceSetBeforeTheSubcommand() {
    #expect(DeviceSet.default.arguments.isEmpty)
    let clones = DeviceSet.testClones
    #expect(clones.path?.hasSuffix("/Library/Developer/XCTestDevices") == true)
    #expect(clones.arguments == ["--set", clones.path!])
}

@Test func aMissingDeviceSetHasNoDevices() async throws {
    let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("SimMonitor-missing-set-\(UUID().uuidString)").path
    #expect(try await Simctl.list(in: DeviceSet(path: path)).isEmpty)
    // simctl would have created it if asked.
    #expect(!FileManager.default.fileExists(atPath: path))
}

@Test func listsTheRealTestCloneSet() async throws {
    let clones = try await Simctl.list(in: .testClones)
    #expect(clones.allSatisfy { $0.devicePath.contains("/XCTestDevices/") })
}

@Test func extractsUDIDFromACloneLaunchd() {
    let args = "launchd_sim /Users/me/Library/Developer/XCTestDevices/a7ddad07-460a-436f-8579-52080559dec2/data/var/run/launchd_bootstrap.plist"
    #expect(ProcessSampler.udid(inLaunchdArguments: args) == "A7DDAD07-460A-436F-8579-52080559DEC2")
}

// MARK: - Simulator pool

@Test func parsesPoolClaims() throws {
    let json = """
    {
      "devices": {
        "2a857018-bb12-4b54-b9a7-a46675aa30b7": {
          "booted_by_pool": true, "created_at": 1796925620, "last_used": 1796925634, "managed": true,
          "claim": {"owner": "sim-monitor@main", "status": "ready", "claimed_at": 1796925000,
                    "expires_at": 1796928600, "note": ""}
        },
        "BF99E786-DB3D-47DD-99A2-F811A1407D03": {
          "booted_by_pool": false, "claim": null, "created_at": 1796925593, "last_used": 1796926326, "managed": true
        },
        "CCCCCCCC-0000-0000-0000-000000000000": {
          "claim": {"owner": "old@branch", "status": "ready", "claimed_at": 1, "expires_at": 2}
        }
      }
    }
    """
    let now = Date(timeIntervalSince1970: 1796926200)
    let claims = try SimPool.parseClaims(Data(json.utf8), at: now)
    // Unclaimed and expired devices are left out, and UDIDs match simctl's uppercase.
    #expect(Array(claims.keys) == ["2A857018-BB12-4B54-B9A7-A46675AA30B7"])
    let claim = try #require(claims["2A857018-BB12-4B54-B9A7-A46675AA30B7"])
    #expect(claim.owner == "sim-monitor@main")
    #expect(claim.note == nil)
    #expect(claim.minutesLeft(at: now) == 40)
    #expect(claim.minutesLeft(at: now.addingTimeInterval(7200)) == 0)
}

@Test func readsTheRealPoolStateIfThereIsOne() {
    // Never throws or crashes, whether or not simpool has run on this machine.
    _ = SimPool.claims()
}

@Test func treatsClonesOfABootedDeviceAsInUse() {
    func clone(_ name: String, _ state: Simulator.State) -> Simulator {
        Simulator(
            udid: name, name: name, state: state, runtimeIdentifier: "", runtimeName: "",
            deviceTypeName: "", family: .iPhone, dataPath: "", dataSize: 0
        )
    }
    let clones = [
        clone("Clone 1 of A", .booted),
        clone("Clone 2 of A", .shutdown),
        clone("Clone 1 of B", .shutdown),
        clone("Clone 1 of C", .booting),
        clone("Leftover", .shutdown),
    ]
    #expect(clones.map { $0.isCloneInUse(among: clones) } == [true, true, false, true, false])
}
