import Foundation

/// Point-in-time CPU and GPU die sensor readings.
public struct SensorSnapshot: Equatable {
    public let cpuTemps: [Double]
    public let gpuTemps: [Double]

    public init(cpuTemps: [Double], gpuTemps: [Double]) {
        self.cpuTemps = cpuTemps
        self.gpuTemps = gpuTemps
    }

    public var cpuMax: Double? { cpuTemps.max() }

    public var cpuAvg: Double? {
        guard !cpuTemps.isEmpty else { return nil }
        return cpuTemps.reduce(0, +) / Double(cpuTemps.count)
    }

    public var gpuMax: Double? { gpuTemps.max() }

    public var hottest: Double? { (cpuTemps + gpuTemps).max() }

    public func temperature(_ source: TempSource) -> Double? {
        switch source {
        case .cpuMax: return cpuMax
        case .cpuAvg: return cpuAvg
        case .gpuMax: return gpuMax
        case .hottest: return hottest
        case .smart: return SmartTempPolicy.effectiveTemp(base: cpuAvg, hotspot: hottest)
        }
    }
}

/// Smart temperature policy: tracks CPU average for low daily noise while blending toward
/// the CPU/GPU hotspot when a localized core or GPU heats up, with high-temp protection at 90 °C+.
enum SmartTempPolicy {
    static let deadband: Double = 8.0
    static let fullBlendGap: Double = 28.0
    static let highTempFloor: Double = 90.0

    static func blendWeight(base: Double, hotspot: Double) -> Double {
        let gap = hotspot - base
        if gap <= deadband { return 0 }
        return min(max((gap - deadband) / (fullBlendGap - deadband), 0), 1)
    }

    static func effectiveTemp(base: Double?, hotspot: Double?) -> Double? {
        switch (base, hotspot) {
        case (nil, nil):
            return nil
        case (nil, let h?):
            return h
        case (let b?, nil):
            return b
        case (let b?, let h?):
            if h >= highTempFloor { return max(b, h) }
            return b + blendWeight(base: b, hotspot: h) * max(h - b, 0)
        }
    }

    static func targetRPM(curve: FanConfig, smoothedBase: Double?, smoothedHotspot: Double?) -> Double? {
        guard let hotspot = smoothedHotspot ?? smoothedBase else { return nil }
        guard let base = smoothedBase else { return curve.rpm(at: hotspot) }
        let baseRPM = curve.rpm(at: base)
        let hotspotRPM = curve.rpm(at: hotspot)
        let w = blendWeight(base: base, hotspot: hotspot)
        var rpm = baseRPM + w * max(hotspotRPM - baseRPM, 0)
        if hotspot >= highTempFloor {
            rpm = max(rpm, hotspotRPM)
        }
        return rpm
    }
}

/// Stateful fan control loop logic (smoothing, spin-up delay, hysteresis, critical protection).
public struct FanController {
    public struct Decision: Equatable {
        public enum Action: Equatable {
            case handBack(reason: String?)
            case waitForSpinUp(remaining: Double)
            case setManual(rpm: Double, mode: String)
        }

        public let action: Action
        public let status: DaemonStatus
        public let logMessage: String?

        public init(action: Action, status: DaemonStatus, logMessage: String? = nil) {
            self.action = action
            self.status = status
            self.logMessage = logMessage
        }
    }

    public let interval: Double
    public let hysteresis: Double
    var smoothedPrimary: Double?
    var smoothedHotspot: Double?
    public internal(set) var active = false
    private var wantedSince: Date?
    private var lastSource: TempSource?

    public init(interval: Double = 2.0, hysteresis: Double = 3.0) {
        self.interval = interval
        self.hysteresis = hysteresis
    }

    public mutating func reset() {
        active = false
        wantedSince = nil
    }

    private func smooth(previous: Double?, raw: Double, smoothing: Double) -> Double {
        // Rising temps react 3x faster than falling ones so we never lag behind a heat spike.
        let tau = max(smoothing, 0.1) / (raw > (previous ?? raw) ? 3 : 1)
        let alpha = 1 - exp(-interval / tau)
        return previous.map { $0 + alpha * (raw - $0) } ?? raw
    }

    public mutating func step(
        config: FanConfig,
        snapshot: SensorSnapshot,
        fanMin: Double,
        fanMax: Double,
        now: Date = Date()
    ) -> Decision {
        if lastSource != config.source {
            smoothedPrimary = nil
            smoothedHotspot = nil
            wantedSince = nil
            lastSource = config.source
        }

        let rawDisplay = snapshot.temperature(config.source)

        guard config.enabled else {
            let wasActive = active
            reset()
            let msg = wasActive ? "fans → macOS (curve disabled)" : nil
            return Decision(
                action: .handBack(reason: "curve disabled"),
                status: DaemonStatus(updated: now, temp: rawDisplay, smoothedTemp: nil, targetRPM: nil, mode: "auto", message: "curve disabled"),
                logMessage: msg
            )
        }

        guard let rawDisplay else {
            let wasActive = active
            reset()
            let msg = wasActive ? "fans → macOS" : nil
            return Decision(
                action: .handBack(reason: nil),
                status: DaemonStatus(updated: now, temp: nil, smoothedTemp: nil, targetRPM: nil, mode: "error", message: "no temperature reading — macOS in control"),
                logMessage: msg
            )
        }

        let rawCritical: Double
        let smoothedDisplay: Double
        let rawTarget: Double
        let hystTarget: Double
        if config.source == .smart {
            let rawHotspot = snapshot.hottest ?? rawDisplay
            let sHotspot = smooth(previous: smoothedHotspot, raw: rawHotspot, smoothing: config.smoothing)
            smoothedHotspot = sHotspot

            if let rawBase = snapshot.cpuAvg {
                smoothedPrimary = smooth(previous: smoothedPrimary, raw: rawBase, smoothing: config.smoothing)
            } else {
                smoothedPrimary = nil
            }

            smoothedDisplay = SmartTempPolicy.effectiveTemp(base: smoothedPrimary, hotspot: sHotspot) ?? sHotspot

            rawCritical = rawHotspot
            rawTarget = SmartTempPolicy.targetRPM(curve: config, smoothedBase: smoothedPrimary, smoothedHotspot: sHotspot) ?? 0
            hystTarget = SmartTempPolicy.targetRPM(
                curve: config,
                smoothedBase: smoothedPrimary.map { $0 + hysteresis },
                smoothedHotspot: sHotspot + hysteresis
            ) ?? 0
        } else {
            rawCritical = rawDisplay
            smoothedDisplay = smooth(previous: smoothedPrimary, raw: rawDisplay, smoothing: config.smoothing)
            smoothedPrimary = smoothedDisplay
            smoothedHotspot = nil
            rawTarget = config.rpm(at: smoothedDisplay)
            hystTarget = config.rpm(at: smoothedDisplay + hysteresis)
        }

        if rawCritical >= config.criticalTemp {
            let wasActive = active
            let target = fanMax
            active = true
            wantedSince = nil
            let msg = wasActive ? nil : String(format: "critical %.1f °C → fans max", rawCritical)
            return Decision(
                action: .setManual(rpm: target, mode: "critical"),
                status: DaemonStatus(updated: now, temp: rawCritical, smoothedTemp: smoothedDisplay, targetRPM: target, mode: "critical", message: nil),
                logMessage: msg
            )
        }

        let wantActive = active ? (hystTarget >= fanMin) : (rawTarget >= fanMin)

        if !wantActive {
            let wasActive = active
            reset()
            let reason = String(format: "%.1f °C, below curve minimum", smoothedDisplay)
            let msg = wasActive ? "fans → macOS (\(reason))" : nil
            return Decision(
                action: .handBack(reason: reason),
                status: DaemonStatus(updated: now, temp: rawDisplay, smoothedTemp: smoothedDisplay, targetRPM: nil, mode: "auto", message: "below curve minimum — macOS idle"),
                logMessage: msg
            )
        }

        var spinUpLog: String?
        if !active {
            let since = wantedSince ?? now
            wantedSince = since
            let waited = now.timeIntervalSince(since)
            if waited < config.spinUpDelay {
                let remaining = config.spinUpDelay - waited
                return Decision(
                    action: .waitForSpinUp(remaining: remaining),
                    status: DaemonStatus(
                        updated: now,
                        temp: rawDisplay,
                        smoothedTemp: smoothedDisplay,
                        targetRPM: nil,
                        mode: "auto",
                        message: String(format: "waiting — fans start in %.0f s if it stays warm", remaining)
                    )
                )
            }
            spinUpLog = String(format: "%.1f °C → fans on (%.0f rpm)", smoothedDisplay, max(rawTarget, fanMin))
        }

        let target = min(max(rawTarget, fanMin), fanMax)
        active = true
        wantedSince = nil
        return Decision(
            action: .setManual(rpm: target, mode: "curve"),
            status: DaemonStatus(updated: now, temp: rawDisplay, smoothedTemp: smoothedDisplay, targetRPM: target, mode: "curve", message: nil),
            logMessage: spinUpLog
        )
    }
}
