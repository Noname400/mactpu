import Foundation

enum Profile: String, CaseIterable {
    case auto, smart, quiet, off
    var title: String {
        switch self {
        case .auto: "Авто"
        case .smart: "Интеллектуальный"
        case .quiet: "Тихий"
        case .off: "Выключено"
        }
    }
}

struct Fan: Codable {
    let id: Int
    let rpm, min, max: Int?
}

enum Plan: Equatable { case system, boost([Int]) }

func plan(_ profile: Profile, _ thermal: ProcessInfo.ThermalState,
          _ temperature: Double?, _ trend: Double?, _ fans: [Fan]) -> Plan {
    guard profile == .smart || profile == .quiet,
          thermal == .nominal || thermal == .fair,
          let t = temperature, (15...115).contains(t), !fans.isEmpty else { return .system }
    let fraction: Double
    if t >= 90 { fraction = 0.65 }
    else if t >= 83 { fraction = 0.45 }
    else if profile == .smart, t >= 70, t >= 76 || (trend ?? 0) >= 0.8 { fraction = 0.25 }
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

func topCPU(_ text: String) -> [CPUProcess] {
    text.split(whereSeparator: \.isNewline).compactMap { line -> CPUProcess? in
        let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard fields.count == 3, let pid = Int(fields[0]), pid > 0,
              let cpu = Double(fields[1]), cpu.isFinite, cpu > 0 else { return nil }
        let name = fields[2].split(separator: "/").last ?? fields[2]
        let safeName = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return CPUProcess(pid: pid, cpu: cpu, name: String(String.UnicodeScalarView(safeName)))
    }.sorted { $0.cpu == $1.cpu ? $0.pid < $1.pid : $0.cpu > $1.cpu }
}
