import Foundation

func collectProcesses(_ thermal: String) -> Bool {
    thermal == "nominal" || thermal == "fair"
}

func safetyWarning(_ thermal: String, _ zones: [String]) -> String? {
    if thermal == "serious" || thermal == "critical" {
        return "Сохраните работу и приостановите тяжёлые задачи. Проверьте вентиляцию."
    }
    guard collectProcesses(thermal) else { return "Тепловой статус macOS неизвестен. Управление недоступно." }
    let missing = ["CPU", "GPU"].filter { !zones.contains($0) }
    return missing.isEmpty ? nil : "Нет данных \(missing.joined(separator: " и ")). Управление недоступно."
}

struct ReturnCheck {
    private let deadline: ContinuousClock.Instant
    private(set) var queueExpired = false
    private var previous = false
    init(start: ContinuousClock.Instant = .now) {
        deadline = start.advanced(by: .seconds(12))
    }
    mutating func observe(closed: Bool, automatic: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        let current = closed && automatic
        defer { previous = current }
        if now >= deadline { queueExpired = true }
        return previous && current
    }
}

let validTemperature = 5.0...125.0

struct HeatTrigger {
    private var hot = 0, cool = 0
    private(set) var active = false
    mutating func update(_ temperature: Double?, urgent: Bool) -> Bool {
        guard let t = temperature, validTemperature.contains(t) else { self = HeatTrigger(); return false }
        hot = t >= 85 ? hot + 1 : 0
        cool = t <= 75 && !urgent ? cool + 1 : 0
        if urgent || t >= 90 || hot >= 2 { active = true }
        if cool >= 5 { active = false }
        return active
    }
}

enum Profile: String, CaseIterable {
    case smart, quiet, off
    var title: String {
        switch self {
        case .smart: "Умный"
        case .quiet: "Тихий"
        case .off: "macOS"
        }
    }
}

struct Fan: Codable {
    let id: Int
    let rpm, min, max: Int?
}

func quietAllowed(_ thermal: String, _ zones: [Double], _ trend: Double?, _ age: Duration) -> Bool {
    guard thermal == "nominal", age >= .zero, age < .seconds(5),
          zones.count >= 2, zones.allSatisfy({ (5..<75).contains($0) }) else { return false }
    return !zones.contains(where: { $0 >= 70 }) || (trend ?? 0) < 0.8
}

func quietRange(_ fans: [Fan]) -> ClosedRange<Int>? {
    guard !fans.isEmpty else { return nil }
    var lower = 1, upper = 15000
    for fan in fans {
        guard let low = fan.min, let high = fan.max, low > 0, high <= 15000, low < high else { return nil }
        lower = max(lower, low)
        upper = min(upper, high)
    }
    return lower < upper ? lower...upper : nil
}

enum Plan: Equatable { case system, boost([Int]) }

func plan(_ profile: Profile, _ thermal: ProcessInfo.ThermalState,
          _ temperature: Double?, _ trend: Double?, _ fans: [Fan]) -> Plan {
    guard profile == .smart,
          thermal == .nominal || thermal == .fair,
          let t = temperature, validTemperature.contains(t), !fans.isEmpty else { return .system }
    let fraction: Double
    if t >= 90 { fraction = 0.65 }
    else if t >= 83 { fraction = 0.45 }
    else if t >= 70, t >= 76 || (trend ?? 0) >= 0.8 { fraction = 0.25 }
    else { return .system }

    var expected: [Int] = []
    var needsBoost = false
    for fan in fans {
        guard let low = fan.min, let high = fan.max, let rpm = fan.rpm,
              low > 0, high > low, high <= 15000, (0...high).contains(rpm) else { return .system }
        let target = low + Int((Double(high - low) * fraction).rounded())
        needsBoost = needsBoost || target > rpm
        expected.append(max(rpm, target))
    }
    return needsBoost ? .boost(expected) : .system
}

struct CPUProcess: Codable {
    let pid: Int
    let cpu: Double
    let name: String
}

func topCPU(_ text: String, byApp: Bool = false, excluding: Set<Int> = []) -> [CPUProcess] {
    var jobs: [CPUProcess] = text.split(whereSeparator: \.isNewline).compactMap { line -> CPUProcess? in
        let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard fields.count == 3, let pid = Int(fields[0]), pid > 0, !excluding.contains(pid),
              let cpu = Double(fields[1]), cpu.isFinite, cpu > 0 else { return nil }
        let path = fields[2].split(separator: "/")
        var name = path.last ?? fields[2]
        if byApp, let app = path.first(where: { $0.hasSuffix(".app") && $0.count > 4 }) { name = app.dropLast(4) }
        let safeName = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return CPUProcess(pid: pid, cpu: cpu, name: String(String.UnicodeScalarView(safeName)))
    }
    if byApp {
        jobs = Dictionary(grouping: jobs, by: \.name).map { name, group in
            CPUProcess(pid: group[0].pid, cpu: group.reduce(0) { $0 + $1.cpu }, name: name)
        }
    }
    return jobs.sorted { $0.cpu == $1.cpu ? $0.pid < $1.pid : $0.cpu > $1.cpu }
}

func plotDomain(_ times: [TimeInterval]) -> ClosedRange<TimeInterval> {
    guard let first = times.min(), let last = times.max() else { return 0...1 }
    return first < last ? first...last : (first - 1)...(last + 1)
}

struct PlotSegments {
    private var frame = 0
    private var last: [String: (frame: Int, time: TimeInterval, start: Int)] = [:]

    mutating func next(_ name: String, at time: TimeInterval) -> String {
        var start = frame
        if let prior = last[name], prior.frame == frame - 1, time > prior.time, time - prior.time < 5 {
            start = prior.start
        }
        last[name] = (frame, time, start)
        return "\(name):\(start)"
    }
    mutating func endFrame() { frame += 1 }
}
struct UsageWindow {
    struct Row {
        let name: String
        var total = 0.0, peak = 0.0, streak = 0.0, longest = 0.0
        var count = 0
        var previousHigh: TimeInterval?
        var average: Double { total / Double(count) }
        var sustained: Bool { streak >= 30 }
    }
    private var entries: [String: Row] = [:]
    private var active: Set<String> = []
    var rows: [Row] {
        entries.values.sorted {
            if $0.sustained != $1.sustained { return $0.sustained }
            return $0.total == $1.total ? $0.name < $1.name : $0.total > $1.total
        }
    }
    mutating func add(_ jobs: [CPUProcess], at time: TimeInterval) {
        let high = Set(jobs.filter { $0.cpu >= 60 }.map(\.name))
        for key in active.subtracting(high) {
            entries[key]?.previousHigh = nil
            entries[key]?.streak = 0
        }
        active = high
        for job in jobs {
            var row = entries[job.name] ?? Row(name: job.name)
            row.count += 1
            row.total += job.cpu
            row.peak = max(row.peak, job.cpu)
            if high.contains(job.name) {
                let gap = time - (row.previousHigh ?? time)
                row.streak = gap > 0 && gap < 5 ? row.streak + gap : 0
                row.longest = max(row.longest, row.streak)
                row.previousHigh = time
            }
            entries[job.name] = row
        }
    }
}

struct ThermalAlerts {
    private var highest = 0, normal = 0
    mutating func trigger(_ thermal: String) -> Bool {
        normal = thermal == "nominal" ? min(5, normal + 1) : 0
        if normal == 5 { highest = 0 }
        let level = thermal == "critical" ? 2 : thermal == "serious" ? 1 : 0
        guard level > highest else { return false }
        highest = level
        return true
    }
}

func loadAdvice(_ state: String, cpu: Double?, gpu: Double?, leader: String?) -> String? {
    guard collectProcesses(state), let cpu, let gpu, let leader else { return nil }
    if gpu > cpu && gpu >= 75 { return "Сильнее нагрет GPU. Проверьте видео или рендеринг: нагрузка CPU не объясняет работу GPU." }
    if cpu >= 70 || state == "fair" {
        return "\(leader) долго нагружает CPU. Если задачу можно отложить, приостановите её и сравните температуру через минуту."
    }
    return "\(leader) долго нагружает CPU, но признаков сильного нагрева сейчас нет."
}
