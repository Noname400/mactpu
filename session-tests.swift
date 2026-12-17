// Linked instead of smc.o and control.o. The only sockets here are local pairs.
import Darwin
import Foundation

private enum Rig {
    static var peer: Int32 = -1
    static var requests: [Int32] = []
    static var flags = [0.0, 0.0, 0.0]
    static var time = ContinuousClock.now
    static var access = ServiceAccess.ready
    static func closeService() {
        if peer >= 0 { close(peer); peer = -1 }
        flags = [0, 0, 0]
    }
    @MainActor static func session() -> TurboSession {
        precondition(peer == -1)
        requests = []
        flags = [0, 0, 0]
        access = .ready
        return TurboSession(build: "26B131", checkAccess: { access }, now: { time })
    }
}

func controlOpen(_ mode: Int32) -> Int32 {
    precondition(mode != 0 && Rig.peer == -1)
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    Rig.peer = fds[1]
    Rig.requests.append(mode)
    Rig.flags = [1, 1, 1]
    return fds[0]
}
func controlPulse(_ fd: Int32) -> Int32 { Rig.peer >= 0 ? 1 : 0 }
func mactpu_smc_open() -> UInt32 { 1 }
func mactpu_smc_close(_ connection: UInt32) {}
func mactpu_smc_read(_ connection: UInt32, _ key: String) -> Double {
    switch key {
    case "Ftst": Rig.flags[0]
    case "F0Md": Rig.flags[1]
    case "F1Md": Rig.flags[2]
    case "F0Tg", "F1Tg": Rig.flags[0] == 1 ? 5777 : 1350
    default: .nan
    }
}

private func frame(_ cpu: Double = 60, gpu: Double? = 50, thermal: String = "nominal", profile: Profile = .smart) -> Report {
    let fans = (0..<2).map { Fan(id: $0, rpm: Rig.flags[0] == 1 ? 5777 : 1350, min: 1350, max: 5777) }
    var zones = [Zone(name: "CPU", key: "Te05", celsius: cpu)]
    if let gpu { zones.append(Zone(name: "GPU", key: "Tg0k", celsius: gpu)) }
    return Report(profile: profile.rawValue, model: "Mac16,5", chip: "Apple M4 Max", thermal: thermal,
                  smcConnected: true, fanCount: 2, fans: fans, zones: zones, processes: [],
                  recommendation: nil, recommendedRPM: nil, fanMode: FanMode.read { mactpu_smc_read(1, $0) })
}

@main struct SessionTests {
    @MainActor static func main() {
        let s = Rig.session()
        s.update(frame(85)); precondition(!s.pending)
        s.update(frame(85)); s.update(frame(82))
        s.profileChanged(from: .smart, to: .smart)
        precondition(s.mode == .heat && !s.stopping && s.owner(frame()) == .app)
        for _ in 0..<4 { s.update(frame(75)) }
        precondition(!s.stopping)
        s.update(frame(75)); precondition(s.stopping)
        Rig.flags = [0, 0, 0]
        s.update(frame()); s.update(frame()); precondition(s.stopping)
        Rig.closeService(); s.update(frame()); precondition(s.stopping)
        Rig.flags = [0, 0, 1]; s.update(frame()); Rig.flags = [0, 0, 0]
        s.update(frame()); precondition(s.stopping)
        s.update(frame()); precondition(!s.pending && s.owner(frame()) == .system)
        Rig.flags = [1, 1, 1]; s.update(frame()); precondition(s.owner(frame()) == .external)
        Rig.flags = [0, .nan, 0]; s.update(frame()); precondition(s.owner(frame()) == .unknown)
        Rig.flags = [0, 0, 0]; var stale = frame(); stale.sampledAt = .now.advanced(by: .seconds(-6))
        precondition(s.owner(stale) == .unknown && !s.message.contains("Управление у macOS"))
        s.update(frame(65, gpu: 90)); precondition(s.mode == .heat)
        s.update(frame(116, thermal: "critical")); precondition(!s.stopping)
        s.update(frame(90, gpu: nil)); precondition(s.stopping)
        Rig.closeService(); s.update(frame()); s.update(frame()); precondition(!s.pending)

        let retry = Rig.session()
        retry.update(frame(90)); Rig.closeService(); retry.update(frame()); retry.update(frame())
        Rig.time = Rig.time.advanced(by: .seconds(14)); retry.update(frame(90))
        Rig.time = Rig.time.advanced(by: .seconds(2)); retry.update(frame(70))
        precondition(!retry.pending && Rig.requests == [-1])
        retry.update(frame(90)); precondition(retry.mode == .heat)
        retry.start(frame(), .turbo); retry.profileChanged(from: .smart, to: .off)
        Rig.closeService()
        for _ in 0..<5 { retry.update(frame(95, profile: .off)) }
        precondition(!retry.pending && Rig.requests == [-1, -1])

        // Neither a simultaneous access refresh nor missing telemetry should
        // hide a disconnected session or extend the pause on each poll.
        for offline in [true, false] {
            let interrupted = Rig.session()
            interrupted.update(frame(90))
            Rig.time = Rig.time.advanced(by: .seconds(10))
            if offline { Rig.access = .offline }
            Rig.closeService()
            interrupted.update(frame(90, gpu: offline ? 50 : nil))
            precondition(interrupted.stopping)
            Rig.time = Rig.time.advanced(by: .seconds(2)); interrupted.update(frame(90))
            precondition(!interrupted.pending)
            Rig.access = .ready
            Rig.time = Rig.time.advanced(by: .seconds(12)); interrupted.update(frame(90))
            precondition(interrupted.access == .ready && Rig.requests == [-1], "early restart following disconnect")
            Rig.time = Rig.time.advanced(by: .seconds(1)); interrupted.update(frame(90))
            precondition(interrupted.mode == .heat && Rig.requests == [-1, -1])
            interrupted.prepareToQuit(); Rig.closeService()
            precondition(interrupted.pollRelease() == .waiting && interrupted.pollRelease() == .confirmed)
        }

        for level in ["serious", "critical"] {
            for mode in [Cooling.chill, .maximum, .turbo, .fixed(1800)] {
                let m = Rig.session(), emergency = frame(90, thermal: level)
                m.start(emergency, mode); precondition(Rig.requests.isEmpty)
                m.start(frame(), mode); precondition(m.pending)
                m.update(emergency); precondition(m.stopping)
                Rig.closeService()
                for _ in 0..<5 { m.update(emergency) }
                precondition(!m.pending && Rig.requests == [mode.command])
                m.update(frame(90)); precondition(m.mode == .heat)
                m.prepareToQuit(); Rig.closeService()
                precondition(m.pollRelease() == .waiting && m.pollRelease() == .confirmed)
            }
        }
        for second in [11, 12, 13] {
            let q = Rig.session()
            q.start(frame(), .maximum); q.start(frame(), .chill)
            Rig.closeService(); q.update(frame())
            Rig.time = Rig.time.advanced(by: .seconds(second)); q.update(frame())
            precondition(Rig.requests == (second < 12 ? [-1, 120] : [-1]))
            if second >= 12 { precondition(q.message.contains("отменён")) }
            q.prepareToQuit(); Rig.closeService(); _ = q.pollRelease(); _ = q.pollRelease()
        }
        let stop = Rig.session()
        stop.start(frame(), .maximum); stop.profileChanged(from: .off, to: .off)
        precondition(stop.stopping); Rig.closeService(); stop.update(frame()); stop.update(frame())
        precondition(!stop.pending)
        let queued = Rig.session()
        queued.update(frame(90)); queued.start(frame(), .turbo)
        Rig.closeService(); queued.update(frame(92, thermal: "serious"))
        for _ in 0..<4 { queued.update(frame(92, thermal: "critical")) }
        precondition(!queued.pending && Rig.requests == [-1])
        let waiting = Rig.session()
        waiting.start(frame(), .maximum); waiting.start(frame(), .chill)
        Rig.time = Rig.time.advanced(by: .seconds(12)); waiting.update(frame())
        precondition(waiting.owner(frame()) == .unknown && waiting.message.contains("не подтверждён"))
        waiting.start(frame(), .turbo); precondition(waiting.message.contains("не подтверждён"))
        Rig.closeService(); waiting.update(frame()); waiting.update(frame())
        precondition(!waiting.pending && Rig.requests == [-1])
        let manual = Rig.session()
        manual.start(frame(), .maximum); manual.profileChanged(from: .smart, to: .smart)
        precondition(manual.stopping); Rig.closeService(); manual.update(frame()); manual.update(frame())
        precondition(!manual.pending)
        print("Sessions: hysteresis, owner readback, retry, thermal handoff, Stop and queue deadlines passed (simulated)")
    }
}
