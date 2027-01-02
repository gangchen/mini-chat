import Foundation

package struct HostMetrics: Equatable, Sendable {
    package enum MemoryPressure: Int, Sendable {
        case normal = 1
        case warning = 2
        case critical = 4
    }

    package struct LoadAverages: Equatable, Sendable {
        package let oneMinute: Double
        package let fiveMinutes: Double
        package let fifteenMinutes: Double
    }

    package let cpuPercent: Int?
    package let load: LoadAverages?
    package let logicalCPUs: Int?
    package let memoryPressure: MemoryPressure?
    package let availableDiskBytes: Int64?
    package let sampledAt: Date

    package var hasHighLoad: Bool {
        if let cpuPercent, cpuPercent >= 85 { return true }
        guard let load, let logicalCPUs else { return false }
        return load.oneMinute >= Double(logicalCPUs) && load.fiveMinutes >= Double(logicalCPUs)
    }

    package init?(output: String, sampledAt: Date = .now) {
        var fields: [Substring: Substring] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { fields[pair[0]] = pair[1] }
        }

        let cpu = fields["cpu_load"]?.split(whereSeparator: \.isWhitespace) ?? []
        if cpu.count == 4 {
            cpuPercent = Int(cpu[0]).flatMap { (0...100).contains($0) ? 100 - $0 : nil }
            if let one = Double(cpu[1]), let five = Double(cpu[2]), let fifteen = Double(cpu[3]),
               [one, five, fifteen].allSatisfy({ $0.isFinite && $0 >= 0 }) {
                load = LoadAverages(oneMinute: one, fiveMinutes: five, fifteenMinutes: fifteen)
            } else {
                load = nil
            }
        } else {
            cpuPercent = nil
            load = nil
        }
        logicalCPUs = fields["logical_cpus"].flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }
        memoryPressure = fields["memory_pressure"].flatMap { Int($0) }.flatMap(MemoryPressure.init(rawValue:))
        if let kib = fields["disk_available_kib"].flatMap({ Int64($0) }), (0...(Int64.max / 1024)).contains(kib) {
            availableDiskBytes = kib * 1024
        } else {
            availableDiskBytes = nil
        }
        self.sampledAt = sampledAt
        guard cpuPercent != nil || load != nil || memoryPressure != nil || availableDiskBytes != nil else { return nil }
    }

    // iostat's first report averages since boot. Use the second, one-second report.
    static let sampleScript = #"""
        export LC_ALL=C
        /usr/sbin/iostat -dCU -n 0 -w 1 -c 2 2>/dev/null |
            /usr/bin/awk 'NF == 6 && $3 ~ /^[0-9]+$/ { count++; idle=$3; one=$4; five=$5; fifteen=$6 }
                END { if (count >= 2) print "cpu_load=" idle, one, five, fifteen }'
        /usr/sbin/sysctl -n hw.logicalcpu 2>/dev/null | /usr/bin/awk 'NR == 1 { print "logical_cpus=" $1 }'
        /usr/sbin/sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null |
            /usr/bin/awk 'NR == 1 { print "memory_pressure=" $1 }'
        /bin/df -Pk "${HOME:-/System/Volumes/Data}" 2>/dev/null |
            /usr/bin/awk 'NR == 2 && $4 ~ /^[0-9]+$/ { print "disk_available_kib=" $4 }'
        """#
}
