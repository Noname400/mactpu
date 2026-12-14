import Foundation

@main struct Tests {
    static func main() {
        let fans = [Fan(id: 0, rpm: 0, min: 2000, max: 6000), Fan(id: 1, rpm: 2500, min: 2500, max: 7000)]
        precondition(plan(.auto, .nominal, 90, nil, fans) == .system)
        precondition(plan(.off, .critical, 100, 4, fans) == .system)
        precondition(plan(.quiet, .serious, 60, 0, fans) == .system)
        precondition(plan(.smart, .nominal, nil, 4, fans) == .system)
        precondition(plan(.quiet, .nominal, 86, 0, fans) == plan(.smart, .nominal, 86, 0, fans))
        precondition(plan(.quiet, .nominal, 70, 0, fans) == .system)
        precondition(plan(.smart, .nominal, 70, 1, fans) == .boost([3000, 3625]))
        precondition(plan(.smart, .nominal, 70, 0, fans) == .system)
        precondition(plan(.smart, .fair, 130, 5, fans) == .system)
        precondition(plan(.smart, .fair, 100, 5, [Fan(id: 0, rpm: nil, min: 7000, max: 4000)]) == .system)
        precondition(plan(.smart, .fair, 100, 5, [Fan(id: 0, rpm: nil, min: 2000, max: 4000)]) == .system)
        precondition(topCPU("  65  102.3 /path/with spaces\n 12  0.0 idle\n bad\n  57 54.1 /usr/bin/swift").map(\.pid) == [65, 57])
        precondition(topCPU("12 nan bad\n13 inf bad\n14 -1 job").isEmpty)
        let mixed = [Fan(id: 0, rpm: 5000, min: 2000, max: 6000), fans[1]]
        precondition(plan(.smart, .nominal, 76, nil, mixed) == .boost([5000, 3625]))
        let aboveLimit = [Fan(id: 0, rpm: 6500, min: 2000, max: 6000), fans[1]]
        precondition(plan(.smart, .nominal, 76, nil, aboveLimit) == .system)
        print("15 checks passed")
    }
}
