import Foundation

/// Hours, minutes and seconds, such as "1:02:03".
public func formatDuration(_ seconds: Double) -> String {
    let total = Int(seconds.rounded(.down))
    return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
}

extension SessionReport {
    public var markdown: String {
        var out = "## Session"
        if let startedAt { out += " \(ISO8601DateFormatter().string(from: startedAt))" }
        out += "\n\n"
        if let device { out += "\(device)\n\n" }
        if endedUnexpectedly {
            out += "**The app was terminated during this session.**"
            if let lastSignOfLife, elapsed > lastSignOfLife {
                out += " It was last running at \(formatDuration(lastSignOfLife)), and was opened again at \(formatDuration(elapsed)). The time between counts as lost."
            }
            out += "\n\n"
        }

        let share = elapsed > 0 ? captured / elapsed * 100 : 0
        out += "| Measure | Result |\n|---|---|\n"
        out += "| Length | \(formatDuration(elapsed)) |\n"
        out += "| Screen locked | \(formatDuration(lockedSeconds)) |\n"
        out += "| Audio captured | \(formatDuration(captured)) (\(String(format: "%.2f", share))%) |\n"
        out += "| Gaps | \(gaps.count), \(String(format: "%.1f", lost)) s in total |\n"
        out += "| Audio not explained by the gap list | \(String(format: "%.1f", unaccounted)) s |\n"
        if let fileCheck {
            out += "| Audio files | \(fileCheck.files), \(fileCheck.damaged) damaged, \(formatDuration(writtenSeconds)) in total |\n"
        }
        if skippedLines > 0 { out += "| Log lines that couldn't be read | \(skippedLines) |\n" }
        if let battery {
            out += "| Battery | \(String(format: "%.1f ± %.1f", battery.percentPerHour, battery.uncertainty))% per hour, over \(String(format: "%.1f", battery.hours)) h |\n"
        }
        if let memory {
            out += "| Memory | start \(mb(memory.startMB)), peak \(mb(memory.peakMB)), end \(mb(memory.endMB)) |\n"
            if let growth = memory.growthMBPerHour {
                out += "| Memory growth | \(String(format: "%+.2f", growth)) MB per hour |\n"
            }
        }
        if let batteryNote { out += "\n\(batteryNote)\n" }

        out += "\n### Gaps\n\n"
        if gaps.isEmpty { return out + "None.\n" }
        out += "| At | Lasted | Cause | Also seen |\n|---|---|---|---|\n"
        for gap in gaps {
            out += "| \(formatDuration(gap.start)) | \(String(format: "%.2f", gap.duration)) s | \(gap.cause.rawValue) | \(gap.alsoSeen.map(\.rawValue).joined(separator: ", ")) |\n"
        }
        return out
    }

    public var gapsCSV: String {
        var out = "start_s,end_s,duration_s,cause,also_seen,evidence\n"
        for gap in gaps {
            let fields = [decimal(gap.start), decimal(gap.end), decimal(gap.duration), gap.cause.rawValue,
                          gap.alsoSeen.map(\.rawValue).joined(separator: "; "),
                          gap.evidence.joined(separator: "; ")]
            out += fields.map(Self.quote).joined(separator: ",") + "\n"
        }
        return out
    }

    public var samplesCSV: String {
        var out = "t_s,battery_percent,charging,memory_mb,thermal,input,recording\n"
        for (t, s) in samples {
            let battery = s.battery.map { String(format: "%.0f", $0 * 100) } ?? ""
            let fields = [decimal(t), battery, String(s.charging), decimal(s.memoryMB),
                          s.thermal, s.input, String(s.recording)]
            out += fields.map(Self.quote).joined(separator: ",") + "\n"
        }
        return out
    }

    private func mb(_ value: Double) -> String { String(format: "%.1f MB", value) }
    private func decimal(_ value: Double) -> String { String(format: "%.2f", value) }
    private static func quote(_ field: String) -> String {
        guard field.contains(where: { ",\"\n".contains($0) }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
