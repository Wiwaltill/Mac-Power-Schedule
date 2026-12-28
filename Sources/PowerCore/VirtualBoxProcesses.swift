import Foundation
import Darwin

public struct VirtualBoxProcess: Sendable, Equatable {
    public let pid: Int32
    public let uuid: UUID
    public init(pid: Int32, uuid: UUID) { self.pid = pid; self.uuid = uuid }
}

public enum VirtualBoxProcesses {
    /// A complete, read-only snapshot for the configured VM owner. Any unreadable
    /// candidate makes the snapshot unknown rather than proving absence.
    public static func snapshot(userID: UInt32) throws -> [VirtualBoxProcess] {
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), userID, nil, 0)
        guard bytes > 0 else { throw ScheduleError.message("Prozessliste konnte nicht gelesen werden.") }
        var pids = [Int32](repeating: 0, count: Int(bytes) / MemoryLayout<Int32>.size + 1024)
        let capacity = Int32(pids.count * MemoryLayout<Int32>.size)
        let used = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_UID_ONLY), userID, $0.baseAddress, capacity) }
        guard used > 0, used < capacity else { throw ScheduleError.message("Prozessliste ist unvollständig.") }
        var result: [VirtualBoxProcess] = []
        for pid in pids.prefix(Int(used) / MemoryLayout<Int32>.size) where pid > 0 {
            var info = kinfo_proc()
            var infoSize = MemoryLayout<kinfo_proc>.size
            var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            let status = sysctl(&mib, 4, &info, &infoSize, nil, 0)
            if status == 0, infoSize == 0 { continue } // PID no longer exists.
            guard status == 0, infoSize == MemoryLayout<kinfo_proc>.size else {
                if kill(pid, 0) == -1 && errno == ESRCH { continue }
                throw ScheduleError.message("Prozessstatus konnte nicht geprüft werden (PID \(pid)).")
            }
            // Zombies have exited and cannot run a guest; proc_pidpath is absent.
            if info.kp_proc.p_stat == SZOMB { continue }
            guard info.kp_eproc.e_ucred.cr_uid == userID else { throw ScheduleError.message("Prozessbenutzer hat sich während der Prüfung geändert.") }
            // PROC_PIDPATHINFO_MAXSIZE is a C expression macro not imported by Swift.
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else {
                if kill(pid, 0) == -1 && errno == ESRCH { continue }
                throw ScheduleError.message("Prozesspfad konnte nicht geprüft werden (PID \(pid)).")
            }
            let executable = String(cString: path)
            guard ["VirtualBoxVM", "VBoxHeadless", "VirtualBox"].contains(URL(fileURLWithPath: executable).lastPathComponent) else { continue }
            do {
                let arguments = try arguments(of: pid)
                guard let uuid = startUUID(arguments) else {
                    // The VirtualBox manager without --startvm is not a VM frontend.
                    if URL(fileURLWithPath: executable).lastPathComponent == "VirtualBox", !arguments.contains(where: { $0.hasPrefix("--startvm") }) { continue }
                    throw ScheduleError.message("VirtualBox-Prozess kann keiner VM-UUID zugeordnet werden (PID \(pid)).")
                }
                result.append(VirtualBoxProcess(pid: pid, uuid: uuid))
            } catch {
                if kill(pid, 0) == -1 && errno == ESRCH { continue }
                throw error
            }
        }
        return result
    }

    public static func startUUID(_ arguments: [String]) -> UUID? {
        for (index, argument) in arguments.enumerated() {
            if argument == "--startvm", index + 1 < arguments.count { return UUID(uuidString: arguments[index + 1]) }
            if argument.hasPrefix("--startvm=") { return UUID(uuidString: String(argument.dropFirst("--startvm=".count))) }
        }
        return nil
    }

    private static func arguments(of pid: Int32) throws -> [String] {
        var maximum: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var maximumMIB = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&maximumMIB, 2, &maximum, &size, nil, 0) == 0, maximum > 4, maximum <= 16_777_216 else {
            throw ScheduleError.message("Prozessargumente können nicht gelesen werden.")
        }
        var data = [UInt8](repeating: 0, count: Int(maximum))
        size = data.count
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        let status = data.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &size, nil, 0) }
        guard status == 0, size > 4 else { throw ScheduleError.message("Prozessargumente sind nicht verfügbar (PID \(pid)).") }
        return try decodeArguments(Array(data.prefix(size)))
    }

    static func decodeArguments(_ data: [UInt8]) throws -> [String] {
        let size = data.count
        guard size > 4 else { throw ScheduleError.message("Unvollständige Prozessargumente.") }
        let argc = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc <= 65536 else { throw ScheduleError.message("Ungültige Prozessargumente.") }
        var offset = 4
        func string() throws -> String {
            guard offset < size, let end = data[offset..<size].firstIndex(of: 0),
                  let value = String(bytes: data[offset..<end], encoding: .utf8) else { throw ScheduleError.message("Unvollständige Prozessargumente.") }
            offset = end + 1
            return value
        }
        _ = try string() // executable path, then NUL padding, then argc arguments
        while offset < size, data[offset] == 0 { offset += 1 }
        return try (0..<argc).map { _ in try string() }
    }
}
