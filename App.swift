import Darwin
import Foundation

func sysString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, (1...1024).contains(size) else { return nil }
    var chars = [CChar](repeating: 0, count: size + 1)
    guard sysctlbyname(name, &chars, &size, nil, 0) == 0 else { return nil }
    return chars.withUnsafeBufferPointer { $0.baseAddress.flatMap(String.init(validatingCString:)) }
}

struct Zone: Codable {
    let name: String
    let key: String
    let celsius: Double
}

enum FanMode {
    case automatic, manual, unknown
    static func read(_ value: (String) -> Double) -> FanMode {
        let flags = [value("Ftst"), value("F0Md"), value("F1Md")]
        guard flags.allSatisfy({ $0 == 0 || $0 == 1 }) else { return .unknown }
        return flags.contains(1) ? .manual : .automatic
    }
}

struct Report: Codable {
    let profile, model, chip, thermal: String
    let smcConnected: Bool
    let fanCount: Int?
    let fans: [Fan]
    let zones: [Zone]
    let processes: [CPUProcess]
    let recommendation: String?
    let recommendedRPM: [Int]?
    let hardwareWrites = false
    // Local sampling metadata is not part of the CLI JSON contract.
    var sampledAt = ContinuousClock.now
    var applications: [CPUProcess] = []
    var trend: Double? = nil
    var fanMode: FanMode = .unknown
    var age: Duration { sampledAt.duration(to: .now) }
    var fresh: Bool { age >= .zero && age < .seconds(5) }
    var highPressure: Bool { thermal == "serious" || thermal == "critical" }
    var permitsQuiet: Bool { quietAllowed(thermal, zones.map(\.celsius), trend, age) }

    private enum CodingKeys: String, CodingKey {
        case profile, model, chip, thermal, smcConnected, fanCount, fans, zones, processes
        case recommendation, recommendedRPM, hardwareWrites
    }
}

final class Monitor {
    let model = sysString("hw.model") ?? "неизвестно"
    let chip = sysString("machdep.cpu.brand_string") ?? "неизвестно"
    private let connection = mactpu_smc_open()
    private var previous: (key: String, c: Double, t: TimeInterval)?
    deinit { mactpu_smc_close(connection) }

    private func read(_ key: String, _ range: ClosedRange<Double>) -> Double? {
        let n = mactpu_smc_read(connection, key)
        return range.contains(n) ? n : nil
    }

    private func readRPM(_ key: String) -> Int? { read(key, 0...15000).map { Int($0.rounded()) } }

    private func zones() -> [Zone] {
        // Family-specific mappings; a valid number alone cannot identify a die sensor.
        let probes: [(String, [String])]
        if chip.hasPrefix("Apple M4") {
            probes = [
                ("CPU", ["Tp01", "Tp05", "Tp09", "Tp0D", "Tp0V", "Tp0Y", "Tp0b", "Tp0e", "Te05", "Te0S", "Te09", "Te0H"]),
                ("GPU", ["Tg0G", "Tg0H", "Tg1U", "Tg1k", "Tg0K", "Tg0L", "Tg0d", "Tg0e", "Tg0j", "Tg0k"]),
                ("NAND", ["TH0x"])
            ]
        } else if !chip.hasPrefix("Apple"), chip != "неизвестно" {
            probes = [("CPU", ["TC0P", "TC0D"]), ("GPU", ["TG0D", "TG0P"])]
        } else {
            probes = []
        }
        return probes.compactMap { name, keys in
            keys.compactMap { key in read(key, validTemperature).map { Zone(name: name, key: key, celsius: $0) } }
                .max { $0.celsius < $1.celsius }
        }
    }

    private func processes(_ applications: inout [CPUProcess]) -> [CPUProcess] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-axww", "-o", "pid=", "-o", "%cpu=", "-o", "comm="]
        proc.environment = ["LC_ALL": "C"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        let ignored = Set([Int(getpid()), Int(proc.processIdentifier)])
        #if NATIVE
        applications = Array(topCPU(text, byApp: true, excluding: ignored).prefix(10))
        #endif
        return Array(topCPU(text, excluding: ignored).prefix(5))
    }

    func sample(_ profile: Profile) -> Report {
        let sampledAt = ContinuousClock.now
        let thermal = ProcessInfo.processInfo.thermalState
        let count = read("FNum", 0...10).flatMap(Int.init(exactly:))
        let fans = (0..<(count ?? 0)).map { i in
            Fan(id: i, rpm: readRPM("F\(i)Ac"), min: readRPM("F\(i)Mn"), max: readRPM("F\(i)Mx"))
        }
        let zones = zones()
        let state: String
        switch thermal {
        case .nominal: state = "nominal"
        case .fair: state = "fair"
        case .serious: state = "serious"
        case .critical: state = "critical"
        @unknown default: state = "unknown"
        }
        var applications: [CPUProcess] = []
        let jobs = collectProcesses(state) ? processes(&applications) : []
        let hot = zones.filter { $0.name == "CPU" || $0.name == "GPU" }.max { $0.celsius < $1.celsius }
        let now = ProcessInfo.processInfo.systemUptime
        var trend: Double?
        if let hot, let last = previous, last.key == hot.key, (1...10).contains(now - last.t) {
            trend = (hot.celsius - last.c) / (now - last.t)
        }
        previous = hot.map { ($0.key, $0.celsius, now) }
        let advice: String?
        let target: [Int]?
        if case .boost(let rpm) = plan(profile, thermal, hot?.celsius, trend, fans) { target = rpm }
        else { target = nil }
        if let warning = safetyWarning(state, zones.map(\.name)) { advice = warning }
        else if profile == .off { advice = nil }
        else if hot?.name == "GPU", (hot?.celsius ?? 0) >= 75 {
            advice = "Горячее всего в зоне GPU. Проверьте рендеринг, видео и внешние дисплеи."
        } else if let first = jobs.first, first.cpu >= 60, thermal == .fair || (hot?.celsius ?? 0) >= 70 {
            advice = "Проверьте \(first.name): лидер по CPU, но не доказанный источник нагрева."
        } else if count == nil || hot == nil {
            advice = "Часть датчиков недоступна. Не делайте выводов по отсутствующим показаниям."
        } else { advice = "Оставьте управление вентиляторами macOS." }
        var fanMode = FanMode.unknown
        #if NATIVE
        if model == "Mac16,5", count == 2 {
            fanMode = FanMode.read { mactpu_smc_read(connection, $0) }
        }
        #endif
        return Report(profile: profile.rawValue, model: model, chip: chip, thermal: state,
            smcConnected: connection != 0, fanCount: count, fans: fans, zones: zones, processes: jobs,
            recommendation: advice, recommendedRPM: target, sampledAt: sampledAt, applications: applications, trend: trend, fanMode: fanMode)
    }
}

#if !NATIVE
@main private struct App {
    static let usage = "mactpu [--once | --json] [--mode smart|quiet|off]"
    static func main() throws {
        var profile = Profile.smart
        var format = ""
        var args = ArraySlice(CommandLine.arguments.dropFirst())
        var modeSpecified = false
        while let arg = args.popFirst() {
            if arg == "--help" { print(usage); return }
            if arg == "--mode", !modeSpecified, let mode = args.popFirst().flatMap(Profile.init(rawValue:)) {
                profile = mode; modeSpecified = true
            } else if format.isEmpty, arg == "--once" || arg == "--json" { format = arg }
            else { FileHandle.standardError.write(Data((usage + "\n").utf8)); exit(2) }
        }
        let monitor = Monitor()
        if format == "--json" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(monitor.sample(profile)), as: UTF8.self))
        } else if format == "--once" || isatty(STDIN_FILENO) == 0 || isatty(STDOUT_FILENO) == 0 {
            print(render(monitor.sample(profile), profile))
        } else {
            while true {
                print("\u{001B}[2J\u{001B}[H" + render(monitor.sample(profile), profile))
                print("1 Умный · 2 Тихий · 3 macOS · q Выход (Enter)")
                fflush(stdout)
                var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let ready = poll(&input, 1, 2000)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0, let line = readLine() else { return }
                if line == "q" { return }
                if let i = Int(line), (1...Profile.allCases.count).contains(i) { profile = Profile.allCases[i - 1] }
            }
        }
    }

    private static func render(_ r: Report, _ p: Profile) -> String {
        var lines = ["mactpu  |  \(r.chip) (\(r.model))", "Режим: \(p.title)  |  Мониторинг (только чтение)",
                     "Тепловой статус macOS: \(r.thermal)", ""]
        if r.fans.isEmpty { lines.append(r.fanCount == 0 ? "Вентиляторов не обнаружено." : "Число вентиляторов неизвестно.") }
        for f in r.fans {
            lines.append("Вентилятор \(f.id + 1): \(f.rpm.map(String.init) ?? "—") об/мин  [\(f.min.map(String.init) ?? "—")–\(f.max.map(String.init) ?? "—")]")
        }
        if r.zones.isEmpty { lines.append("Температурные датчики недоступны для этой модели.") }
        else { for z in r.zones.sorted(by: { $0.celsius > $1.celsius }) {
            lines.append(String(format: "%@: %.1f °C (%@)", z.name, z.celsius, z.key))
        } }
        lines += ["", "Нагрузка CPU по процессам (100% = одно ядро):"]
        if r.processes.isEmpty { lines.append("  Нет данных") }
        for job in r.processes {
            lines.append(String(format: "  %6.1f%%  %@ [PID %d]", job.cpu, String(job.name.prefix(48)), job.pid))
        }
        if p == .quiet { lines.append("Фиксация общих оборотов доступна только в mactpu.app.") }
        if let targets = r.recommendedRPM {
            lines += ["", "Расчётное усиление охлаждения (не применяется): " + targets.map(String.init).joined(separator: " / ") + " об/мин"]
        }
        if let advice = r.recommendation { lines += ["", advice] }
        return lines.joined(separator: "\n")
    }
}
#endif
