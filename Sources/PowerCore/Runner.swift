import Foundation
import Darwin

private final class TerminationState: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return requested }
        set { lock.lock(); defer { lock.unlock() }; requested = newValue }
    }
}

public enum CommandCancellation: Error, LocalizedError, Equatable {
    case beforeLaunch
    case afterLaunch

    public var errorDescription: String? {
        switch self {
        case .beforeLaunch: "Systemdienst wird beendet; Aktion abgebrochen."
        case .afterLaunch: "Systemdienst wird beendet; laufende Aktion abgebrochen."
        }
    }
}

public enum Command {
    private static let termination = TerminationState()
    public static var terminationRequested: Bool {
        get { termination.value }
        set { termination.value = newValue }
    }
    /// Each command owns a process group, so timeouts also terminate child processes.
    public static func run(_ executable: String, _ arguments: [String], timeout: Int = 30) throws -> String {
        guard !terminationRequested else { throw CommandCancellation.beforeLaunch }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, output.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { environment.forEach { free($0) } }
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = argv.withUnsafeBufferPointer { buffer in
            environment.withUnsafeBufferPointer { env in
                posix_spawn(&pid, executable, &actions, &attributes, buffer.baseAddress!, env.baseAddress!)
            }
        }
        guard result == 0 else { throw ScheduleError.message("Prozess konnte nicht gestartet werden: \(String(cString: strerror(result)))") }
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeout)
        var status: Int32 = 0
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { break }
            if waited == -1 {
                if errno == EINTR { continue }
                kill(-pid, SIGKILL)
                throw ScheduleError.message("Prozessstatus konnte nicht gelesen werden.")
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber)?.intValue ?? 0
            if terminationRequested || ProcessInfo.processInfo.systemUptime >= deadline || size > 1_048_576 {
                kill(-pid, SIGTERM)
                Thread.sleep(forTimeInterval: 0.3)
                kill(-pid, SIGKILL)
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                if terminationRequested { throw CommandCancellation.afterLaunch }
                throw ScheduleError.message(size > 1_048_576 ? "Aktion wegen zu großer Ausgabe abgebrochen (1 MB)." : "Zeitlimit von \(timeout) Sekunden überschritten.")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // A completed command must not leave detached preparation children running.
        kill(-pid, SIGTERM)
        let handle = try FileHandle(forReadingFrom: output)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 1_048_577) ?? Data()
        guard data.count <= 1_048_576 else { throw ScheduleError.message("Aktion wegen zu großer Ausgabe abgebrochen (1 MB).") }
        let text = String(decoding: data, as: UTF8.self)
        guard status == 0 else {
            let reason = status & 0x7f == 0 ? "Exit-Code \((status >> 8) & 0xff)" : "Signal \(status & 0x7f)"
            throw ScheduleError.message("Prozess fehlgeschlagen (\(reason)): \(text.prefix(1500))")
        }
        return text
    }
}

public struct ActionRunner: Sendable {
    public let configuration: Configuration
    public let privileged: Bool
    private let processSnapshot: @Sendable (UInt32) throws -> [VirtualBoxProcess]
    public init(configuration: Configuration, privileged: Bool = false,
                processSnapshot: @escaping @Sendable (UInt32) throws -> [VirtualBoxProcess] = { try VirtualBoxProcesses.snapshot(userID: $0) }) {
        self.configuration = configuration
        self.privileged = privileged
        self.processSnapshot = processSnapshot
    }
    private func run(_ executable: String, _ arguments: [String], timeout: Int) throws -> String {
        if privileged {
            guard configuration.userID >= 501, let user = getpwuid(configuration.userID) else { throw ScheduleError.message("Aktionsbenutzer existiert nicht.") }
            let home = String(cString: user.pointee.pw_dir)
            let name = String(cString: user.pointee.pw_name)
            return try Command.run("/usr/bin/sudo", ["-n", "-H", "-u", "#\(configuration.userID)", "/usr/bin/env", "-i", "HOME=\(home)", "USER=\(name)", "LOGNAME=\(name)", "PATH=/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", executable] + arguments, timeout: timeout)
        }
        return try Command.run(executable, arguments, timeout: timeout)
    }
    public func execute(_ action: Preparation, log: (String) -> Void = { _ in }) throws {
        switch action.kind {
        case .shell:
            _ = try run("/bin/zsh", ["-c", "cd \"$HOME\" && {\n" + action.target + "\n}"], timeout: action.timeout)
        case .application:
            // open -W waits for the application to exit, not merely for its launch.
            _ = try run("/usr/bin/open", ["-W", "-a", action.target], timeout: action.timeout)
        case .virtualBox:
            let deadline = ProcessInfo.processInfo.systemUptime + Double(action.timeout)
            var lastStatusError: String?
            var reportedRetry = false
            var lastReportedState: String?
            var machineUUID: UUID?
            var trackedProcesses: [VirtualBoxProcess] = []
            var shutdownRequested = false
            var absentSince: Double?
            func linesFromUUID(_ output: String) -> [UUID] {
                let fields = output.split(separator: "\n").filter { $0.hasPrefix("UUID=") }
                guard fields.count == 1 else { return [] }
                let raw = String(fields[0].dropFirst("UUID=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard raw.hasPrefix("\""), raw.hasSuffix("\""), let uuid = UUID(uuidString: String(raw.dropFirst().dropLast())) else { return [] }
                return [uuid]
            }
            func remaining(maximum: Int = 15) throws -> Int {
                let value = Int(ceil(deadline - ProcessInfo.processInfo.systemUptime))
                guard value > 0 else {
                    let detail = lastStatusError.map { " Letzter Statusfehler: \($0)" } ?? ""
                    throw ScheduleError.message("VirtualBox-VM hat das Zeitlimit überschritten; ausgeschalteter Zustand nicht bestätigt." + detail)
                }
                return min(value, maximum)
            }
            func stoppedByFallback() throws -> Bool {
                guard shutdownRequested, !trackedProcesses.isEmpty, let uuid = machineUUID else { return false }
                let output = try run(configuration.vboxPath, ["list", "runningvms"], timeout: remaining())
                var running = Set<UUID>()
                for line in output.split(separator: "\n") {
                    let text = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard text.hasPrefix("\""), text.hasSuffix("}"),
                          let marker = text.range(of: "\" {", options: .backwards),
                          let entry = UUID(uuidString: String(text[marker.upperBound...].dropLast())) else {
                        throw ScheduleError.message("Liste laufender VMs ist nicht eindeutig lesbar.")
                    }
                    running.insert(entry)
                }
                let processes = try processSnapshot(configuration.userID)
                guard !running.contains(uuid), !processes.contains(where: { $0.uuid == uuid || trackedProcesses.map(\.pid).contains($0.pid) }) else {
                    absentSince = nil
                    return false
                }
                _ = try remaining()
                guard !Command.terminationRequested else { throw CommandCancellation.afterLaunch }
                let now = ProcessInfo.processInfo.systemUptime
                if absentSince == nil { absentSince = now }
                return now - absentSince! >= 3
            }
            func state() throws -> String {
                while true {
                    do {
                        let output = try run(configuration.vboxPath, ["showvminfo", action.target, "--machinereadable"], timeout: remaining())
                        guard !Command.terminationRequested else { throw CommandCancellation.afterLaunch }
                        _ = try remaining()
                        // A read error, missing state or malformed/duplicate field is unknown,
                        // never evidence of poweroff. The opt-in fallback requires separate evidence.
                        let lines = output.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { $0.hasPrefix("VMState=") }
                        guard lines.count == 1 else { throw ScheduleError.message("VirtualBox liefert keinen eindeutigen VM-Status.") }
                        let raw = String(lines[0].dropFirst("VMState=".count))
                        guard raw.range(of: #"^"[a-z]+"$"#, options: .regularExpression) != nil else {
                            throw ScheduleError.message("VirtualBox liefert einen ungültigen VM-Status.")
                        }
                        let value = String(raw.dropFirst().dropLast())
                        if !shutdownRequested {
                            let uuids = linesFromUUID(output)
                            machineUUID = uuids.count == 1 ? uuids.first : nil
                        }
                        absentSince = nil
                        lastStatusError = nil
                        if value != lastReportedState {
                            log("VirtualBox: \(action.target) – Zustand \(value).")
                            lastReportedState = value
                        }
                        return value
                    } catch {
                        // Only read-only status probes are retried, regardless of error wording.
                        // Cancellation remains immediate; the shared action deadline is never reset.
                        guard !Command.terminationRequested else { throw error }
                        lastStatusError = error.localizedDescription
                        if action.allowProcessExitFallback == true {
                            do {
                                if try stoppedByFallback() {
                                    log("VirtualBox: \(action.target) – optionaler Fallback: zuvor erfasster VM-Prozess beendet und VM-UUID wiederholt nicht in laufenden VMs. Sauberer Gast-Shutdown nicht bestätigt.")
                                    return "stopped-by-fallback"
                                }
                            } catch {
                                absentSince = nil
                                lastStatusError = error.localizedDescription
                            }
                        }
                        _ = try remaining()
                        if !reportedRetry {
                            log("VirtualBox: \(action.target) – Status vorübergehend nicht abfragbar; Status wird bis zum Zeitlimit erneut geprüft. Fehler sind keine Ausschaltbestätigung.")
                            reportedRetry = true
                        }
                        Thread.sleep(forTimeInterval: min(1, max(0.01, deadline - ProcessInfo.processInfo.systemUptime)))
                    }
                }
            }
            let initial = try state()
            if initial == "poweroff" { return }
            guard initial == "running" else { throw ScheduleError.message("VM ist \(initial). Sie muss laufen oder bereits ausgeschaltet sein.") }
            if action.allowProcessExitFallback == true {
                do {
                    guard let uuid = machineUUID else { throw ScheduleError.message("VM-UUID konnte nicht eindeutig gelesen werden.") }
                    trackedProcesses = try processSnapshot(configuration.userID).filter { $0.uuid == uuid }
                    guard !trackedProcesses.isEmpty else { throw ScheduleError.message("Kein eindeutig zugeordneter VM-Prozess gefunden.") }
                    log("VirtualBox: \(action.target) – optionaler Prozess-Fallback für VM-UUID \(uuid.uuidString) vorbereitet.")
                } catch {
                    trackedProcesses = []
                    log("VirtualBox: \(action.target) – Prozess-Fallback nicht verfügbar: \(error.localizedDescription) Reguläre Statusprüfung bleibt erforderlich.")
                }
            }
            switch action.resolvedShutdownMethod {
            case .homeAssistantConsole:
                log("VirtualBox: \(action.target) – host shutdown wird über die virtuelle Tastatur an die Home-Assistant-Konsole gesendet.")
                _ = try run(configuration.vboxPath, ["controlvm", action.target, "keyboardputstring", "host shutdown"], timeout: remaining())
                _ = try run(configuration.vboxPath, ["controlvm", action.target, "keyboardputscancode", "1c", "9c"], timeout: remaining())
            case .custom:
                guard let command = action.shutdownCommand, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ScheduleError.message("Eigener Shutdown-Befehl ist leer.")
                }
                log("VirtualBox: \(action.target) – eigener Shutdown-Befehl wird ausgeführt.")
                _ = try run("/bin/zsh", ["-c", "cd \"$HOME\" && {\n" + command + "\n}"], timeout: remaining(maximum: action.timeout))
            case .acpi:
                _ = try run(configuration.vboxPath, ["controlvm", action.target, "acpipowerbutton"], timeout: remaining())
            }
            shutdownRequested = true
            while true {
                let current = try state()
                if current == "poweroff" || current == "stopped-by-fallback" { return }
                guard current == "running" || current == "stopping" else { throw ScheduleError.message("Unerwarteter VM-Status: \(current)") }
                _ = try remaining()
                Thread.sleep(forTimeInterval: min(2, max(0.1, deadline - ProcessInfo.processInfo.systemUptime)))
            }
        }
    }
    public func executeAll(log: (String) -> Void) throws {
        for action in configuration.actions where action.enabled {
            log("Starte: \(action.name)")
            do { try execute(action, log: log); log("Erfolgreich: \(action.name)") }
            catch { throw ScheduleError.message("\(action.name): \(error.localizedDescription)") }
        }
    }
}
