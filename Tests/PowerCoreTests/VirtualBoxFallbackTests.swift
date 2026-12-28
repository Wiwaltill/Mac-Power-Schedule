import XCTest
@testable import PowerCore

final class VirtualBoxFallbackTests: XCTestCase {
    private let uuid = UUID(uuidString: "6A44B2A8-05B7-4F63-B019-D53771FD0C68")!
    private func fixture(list: String = "exit 0", uuidField: Bool = true) throws -> (URL, Configuration) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("VBoxManage")
        try """
        #!/bin/sh
        cd "$(dirname "$0")"
        case "$1" in
          showvminfo)
            if [ -f sent ]; then echo 'Unknown status error' >&2; exit 1; fi
            echo 'VMState="running"'
            \(uuidField ? "echo 'UUID=\"\(uuid.uuidString)\"'" : "true");;
          controlvm) touch sent;;
          list) echo checked >> checks; \(list);;
          *) exit 2;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        var config = Configuration()
        config.vboxPath = script.path
        var action = Preparation()
        action.target = "Home Assistant"
        action.timeout = 7
        action.allowProcessExitFallback = true
        config.actions = [action]
        return (directory, config)
    }

    func testFallbackRequiresTrackedProcessExitAndRepeatedUUIDAbsence() throws {
        // Another VM can remain running, even if its display name matches.
        let (directory, config) = try fixture(list: "echo '\"Home Assistant\" {11111111-1111-1111-1111-111111111111}'")
        defer { try? FileManager.default.removeItem(at: directory) }
        let vm = VirtualBoxProcess(pid: 88, uuid: uuid)
        let runner = ActionRunner(configuration: config, processSnapshot: { _ in
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("sent").path) ? [] : [vm]
        })
        var lines: [String] = []
        let started = ProcessInfo.processInfo.systemUptime
        try runner.executeAll { lines.append($0) }
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 3)
        XCTAssertTrue(lines.contains { $0.contains("Sauberer Gast-Shutdown nicht bestätigt") })
        XCTAssertFalse(lines.contains { $0.contains("Zustand poweroff") })
        XCTAssertGreaterThanOrEqual(try String(contentsOf: directory.appendingPathComponent("checks"), encoding: .utf8).split(separator: "\n").count, 2)
    }

    func testFallbackCannotReleaseWhileProcessOrRunningUUIDExists() throws {
        for processAlive in [true, false] {
            let (directory, fixture) = try fixture(list: processAlive ? "exit 0" : "echo '\"Different name\" {\(uuid.uuidString)}'")
            defer { try? FileManager.default.removeItem(at: directory) }
            var config = fixture
            config.actions[0].timeout = 1
            let vm = VirtualBoxProcess(pid: 88, uuid: uuid)
            let runner = ActionRunner(configuration: config, processSnapshot: { _ in
                processAlive || !FileManager.default.fileExists(atPath: directory.appendingPathComponent("sent").path) ? [vm] : []
            })
            XCTAssertThrowsError(try runner.executeAll { _ in })
        }
    }

    func testUnreadableListsAndMissingInitialIdentityNeverRelease() throws {
        for mode in ["listError", "malformedList", "processError", "processErrorAfter", "noUUID", "noInitialProcess", "disabled"] {
            let list = mode == "listError" ? "exit 1" : mode == "malformedList" ? "echo 'unreadable list'" : "exit 0"
            let (directory, fixture) = try fixture(list: list, uuidField: mode != "noUUID")
            defer { try? FileManager.default.removeItem(at: directory) }
            var config = fixture
            config.actions[0].timeout = 1
            if mode == "disabled" { config.actions[0].allowProcessExitFallback = nil }
            let vm = VirtualBoxProcess(pid: 88, uuid: uuid)
            let runner = ActionRunner(configuration: config, processSnapshot: { _ in
                if mode == "processError" { throw ScheduleError.message("Unreadable processes") }
                if mode == "processErrorAfter", FileManager.default.fileExists(atPath: directory.appendingPathComponent("sent").path) { throw ScheduleError.message("Unreadable process snapshot after shutdown") }
                if mode == "noInitialProcess" { return [] }
                return FileManager.default.fileExists(atPath: directory.appendingPathComponent("sent").path) ? [] : [vm]
            })
            var lines: [String] = []
            XCTAssertThrowsError(try runner.executeAll { lines.append($0) }, mode)
            XCTAssertFalse(lines.contains { $0.contains("Sauberer Gast-Shutdown nicht bestätigt") }, mode)
        }
    }

    func testOnlyExactStartUUIDArgumentsMatch() {
        XCTAssertEqual(VirtualBoxProcesses.startUUID(["VirtualBoxVM", "--startvm", uuid.uuidString]), uuid)
        XCTAssertEqual(VirtualBoxProcesses.startUUID(["VBoxHeadless", "--startvm=\(uuid.uuidString)"]), uuid)
        XCTAssertNil(VirtualBoxProcesses.startUUID(["VirtualBox", "--comment", uuid.uuidString]))
        XCTAssertNil(VirtualBoxProcesses.startUUID(["VBoxHeadless", "--startvm", "Home Assistant"]))
        XCTAssertNil(VirtualBoxProcesses.startUUID(["VBoxHeadless", "--startvm"]))
    }

    func testRestartedVMOrReusedTrackedPIDBlocksFallback() throws {
        for reusePID in [true, false] {
            let (directory, fixture) = try fixture()
            defer { try? FileManager.default.removeItem(at: directory) }
            var config = fixture
            config.actions[0].timeout = 1
            let original = VirtualBoxProcess(pid: 88, uuid: uuid)
            let replacement = VirtualBoxProcess(pid: reusePID ? 88 : 89,
                uuid: reusePID ? UUID(uuidString: "11111111-1111-1111-1111-111111111111")! : uuid)
            let runner = ActionRunner(configuration: config, processSnapshot: { _ in
                FileManager.default.fileExists(atPath: directory.appendingPathComponent("sent").path) ? [replacement] : [original]
            })
            XCTAssertThrowsError(try runner.executeAll { _ in })
        }
    }

    func testLegacyConfigurationsKeepFallbackDisabledAndOptInRoundTrips() throws {
        var action = Preparation()
        XCTAssertNotEqual(action.allowProcessExitFallback, true)
        action.allowProcessExitFallback = true
        let decoded = try JSONDecoder().decode(Preparation.self, from: JSONEncoder().encode(action))
        XCTAssertEqual(decoded.allowProcessExitFallback, true)
    }

    func testNativeArgumentDecodingUsesArgcNotEnvironment() throws {
        var argc: Int32 = 3
        let prefix = withUnsafeBytes(of: &argc) { Array($0) }
        let data = prefix + Array("/Applications/VirtualBox.app/Contents/MacOS/VirtualBoxVM\0\0\0VirtualBoxVM\0--startvm\0\(uuid.uuidString)\0FAKE=--startvm\0OTHER=1\0".utf8)
        let arguments = try VirtualBoxProcesses.decodeArguments(data)
        XCTAssertEqual(arguments, ["VirtualBoxVM", "--startvm", uuid.uuidString])
        XCTAssertEqual(VirtualBoxProcesses.startUUID(arguments), uuid)
        XCTAssertThrowsError(try VirtualBoxProcesses.decodeArguments(Array(data.prefix(12))))
        XCTAssertThrowsError(try VirtualBoxProcesses.decodeArguments([0, 0, 0, 0, 0]))
    }

    func testFailedShutdownNeverFallsBack() throws {
        let (directory, fixture) = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("VBoxManage")
        var content = try String(contentsOf: script, encoding: .utf8)
        content = content.replacingOccurrences(of: "controlvm) touch sent;;", with: "controlvm) touch sent; exit 1;;")
        try content.write(to: script, atomically: true, encoding: .utf8)
        let vm = VirtualBoxProcess(pid: 88, uuid: uuid)
        let runner = ActionRunner(configuration: fixture, processSnapshot: { _ in
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("sent").path) ? [] : [vm]
        })
        XCTAssertThrowsError(try runner.executeAll { _ in })
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("checks").path))
    }
}
