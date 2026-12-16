import Foundation
import Testing
@testable import SMCKit

@Suite("Smart temperature")
struct SmartTempTests {
    private let fanMin = 1200.0
    private let fanMax = 5779.0

    private func m1ProConfig(source: TempSource = .smart) -> FanConfig {
        var c = FanConfig()
        c.enabled = true
        c.source = source
        c.smoothing = 9
        c.spinUpDelay = 5
        c.criticalTemp = 95
        c.points = [
            .init(temp: 40, rpm: 0),
            .init(temp: 48, rpm: 1200),
            .init(temp: 55, rpm: 2000),
            .init(temp: 65, rpm: 2500),
            .init(temp: 70, rpm: 2700),
            .init(temp: 75, rpm: 3000),
            .init(temp: 80, rpm: 3600),
            .init(temp: 85, rpm: 5050),
            .init(temp: 90, rpm: 5779),
        ]
        return c
    }

    private func runAfterSpinUp(
        controller: inout FanController,
        config: FanConfig,
        snapshot: SensorSnapshot,
        start: Date = Date(timeIntervalSince1970: 1_000)
    ) -> FanController.Decision {
        _ = controller.step(config: config, snapshot: snapshot, fanMin: fanMin, fanMax: fanMax, now: start)
        return controller.step(
            config: config,
            snapshot: snapshot,
            fanMin: fanMin,
            fanMax: fanMax,
            now: start.addingTimeInterval(config.spinUpDelay + 1)
        )
    }

    @Test func lowLoadFollowsCpuAverageAndStaysQuieterThanHottest() throws {
        let cfg = m1ProConfig(source: .smart)
        let snap = SensorSnapshot(cpuTemps: [50, 60], gpuTemps: [58]) // avg 55, cpuMax 60, gpuMax 58
        var controller = FanController()
        let decision = runAfterSpinUp(controller: &controller, config: cfg, snapshot: snap)

        #expect(decision.action == .setManual(rpm: 2000, mode: "curve"))
        #expect(2000 < cfg.rpm(at: 60))
    }

    @Test func hotspotGapRaisesTargetAboveAverageOnly() throws {
        let cfg = m1ProConfig(source: .smart)
        let snap = SensorSnapshot(cpuTemps: [54.5, 54.5, 54.5, 54.5, 82], gpuTemps: [65]) // avg 60, cpuMax 82
        var controller = FanController()
        let decision = runAfterSpinUp(controller: &controller, config: cfg, snapshot: snap)

        guard case .setManual(let rpm, let mode) = decision.action else {
            Issue.record("Expected setManual, got \(decision.action)")
            return
        }
        let avgOnlyRPM = cfg.rpm(at: 60)      // 2250
        let hotspotOnlyRPM = cfg.rpm(at: 82)  // 4180
        #expect(mode == "curve")
        #expect(rpm > avgOnlyRPM)
        #expect(rpm <= hotspotOnlyRPM)
    }

    @Test func highTempHotspotEntersProtectionZone() throws {
        let cfg = m1ProConfig(source: .smart)
        let snap = SensorSnapshot(cpuTemps: [64.5, 64.5, 64.5, 64.5, 92], gpuTemps: [80]) // avg 70, cpuMax 92
        var controller = FanController()
        let decision = runAfterSpinUp(controller: &controller, config: cfg, snapshot: snap)

        guard case .setManual(let rpm, let mode) = decision.action else {
            Issue.record("Expected setManual, got \(decision.action)")
            return
        }
        #expect(mode == "curve")
        #expect(rpm >= cfg.rpm(at: 90))
        #expect(rpm == fanMax)
    }

    @Test func criticalCpuHotspotTriggersMaxSpeedImmediately() throws {
        let cfg = m1ProConfig(source: .smart)
        let snap = SensorSnapshot(cpuTemps: [75, 75, 75, 75, 100], gpuTemps: [85]) // avg 80, cpuMax 100
        var controller = FanController()
        let decision = controller.step(config: cfg, snapshot: snap, fanMin: fanMin, fanMax: fanMax)

        #expect(decision.action == .setManual(rpm: fanMax, mode: "critical"))
        #expect(decision.status.mode == "critical")
        #expect(decision.status.temp == 100)
    }

    @Test func criticalGpuHotspotBypassesSpinUpDelay() throws {
        let cfg = m1ProConfig(source: .smart)
        let snap = SensorSnapshot(cpuTemps: [52.5, 52.5, 52.5, 52.5, 65], gpuTemps: [95]) // avg 55, gpuMax 95
        var controller = FanController()
        let t0 = Date(timeIntervalSince1970: 2_000)

        // First tick while idle (within 5s spinUpDelay) must still immediately go critical.
        let decision = controller.step(config: cfg, snapshot: snap, fanMin: fanMin, fanMax: fanMax, now: t0)
        #expect(decision.action == .setManual(rpm: fanMax, mode: "critical"))
        #expect(decision.status.mode == "critical")
        #expect(decision.status.temp == 95)
    }

    @Test func missingAllSensorsHandsBackToMacOS() throws {
        let cfg = m1ProConfig(source: .smart)
        let snap = SensorSnapshot(cpuTemps: [], gpuTemps: [])
        var controller = FanController()
        controller.active = true

        let decision = controller.step(config: cfg, snapshot: snap, fanMin: fanMin, fanMax: fanMax)
        #expect(decision.action == .handBack(reason: nil))
        #expect(decision.status.mode == "error")
        #expect(!controller.active)
    }

    @Test func missingCpuOrGpuUsesRemainingHotspotProtection() throws {
        let cfg = m1ProConfig(source: .smart)

        // CPU missing, GPU at 82 °C -> follows GPU hotspot
        var cpuMissingCtrl = FanController()
        let gpuWarmSnap = SensorSnapshot(cpuTemps: [], gpuTemps: [82])
        let gpuWarmDecision = runAfterSpinUp(controller: &cpuMissingCtrl, config: cfg, snapshot: gpuWarmSnap)
        #expect(gpuWarmDecision.action == .setManual(rpm: cfg.rpm(at: 82), mode: "curve"))

        // CPU missing, GPU at 96 °C -> triggers critical immediately
        let gpuCritDecision = cpuMissingCtrl.step(
            config: cfg,
            snapshot: SensorSnapshot(cpuTemps: [], gpuTemps: [96]),
            fanMin: fanMin,
            fanMax: fanMax
        )
        #expect(gpuCritDecision.action == .setManual(rpm: fanMax, mode: "critical"))

        // GPU missing, CPU avg 60 / max 82 -> still blends toward CPU hotspot
        var gpuMissingCtrl = FanController()
        let cpuOnlySnap = SensorSnapshot(cpuTemps: [54.5, 54.5, 54.5, 54.5, 82], gpuTemps: [])
        let cpuOnlyDecision = runAfterSpinUp(controller: &gpuMissingCtrl, config: cfg, snapshot: cpuOnlySnap)
        guard case .setManual(let rpm, _) = cpuOnlyDecision.action else {
            Issue.record("Expected setManual, got \(cpuOnlyDecision.action)")
            return
        }
        #expect(rpm > cfg.rpm(at: 60))
    }

    @Test func spinUpDelayAndHysteresisWorkInSmartMode() throws {
        let cfg = m1ProConfig(source: .smart)
        var controller = FanController(interval: 2.0, hysteresis: 3.0)
        let t0 = Date(timeIntervalSince1970: 3_000)

        // Warm enough to start (>= 48 °C -> >= 1200 rpm): waits for 5s spinUpDelay
        let warm = SensorSnapshot(cpuTemps: [50], gpuTemps: [48])
        let d1 = controller.step(config: cfg, snapshot: warm, fanMin: fanMin, fanMax: fanMax, now: t0)
        #expect(d1.action == .waitForSpinUp(remaining: 5))
        #expect(!controller.active)

        let d2 = controller.step(config: cfg, snapshot: warm, fanMin: fanMin, fanMax: fanMax, now: t0.addingTimeInterval(3))
        #expect(d2.action == .waitForSpinUp(remaining: 2))
        #expect(!controller.active)

        let d3 = controller.step(config: cfg, snapshot: warm, fanMin: fanMin, fanMax: fanMax, now: t0.addingTimeInterval(5))
        #expect(d3.action == .setManual(rpm: cfg.rpm(at: 50), mode: "curve"))
        #expect(controller.active)

        // Cooling down: with smoothing=9 and t=46.5, smoothed stays within hysteresis (46.5 + 3 = 49.5 >= 48)
        controller.smoothedPrimary = 46.5
        controller.smoothedHotspot = 46.5
        let coolHold = SensorSnapshot(cpuTemps: [46.5], gpuTemps: [46.5])
        let d4 = controller.step(config: cfg, snapshot: coolHold, fanMin: fanMin, fanMax: fanMax, now: t0.addingTimeInterval(7))
        #expect(d4.action == .setManual(rpm: fanMin, mode: "curve"))
        #expect(controller.active)

        // Below hysteresis threshold (< 45 °C so smoothed + 3 < 48): hands back to macOS
        controller.smoothedPrimary = 43.0
        controller.smoothedHotspot = 43.0
        let coolIdle = SensorSnapshot(cpuTemps: [43.0], gpuTemps: [43.0])
        let d5 = controller.step(config: cfg, snapshot: coolIdle, fanMin: fanMin, fanMax: fanMax, now: t0.addingTimeInterval(9))
        guard case .handBack = d5.action else {
            Issue.record("Expected handBack, got \(d5.action)")
            return
        }
        #expect(!controller.active)
    }

    @Test func smartAndLegacyTempSourcesDecodeAndEncode() throws {
        for source in TempSource.allCases {
            var cfg = FanConfig()
            cfg.source = source
            let data = try JSONEncoder().encode(cfg)
            let decoded = try JSONDecoder().decode(FanConfig.self, from: data)
            #expect(decoded.source == source)
        }
    }

    @Test func disablingAnActiveCurveReturnsControlToMacOS() {
        var cfg = m1ProConfig()
        var controller = FanController()
        let hot = SensorSnapshot(cpuTemps: [96], gpuTemps: [])
        _ = controller.step(config: cfg, snapshot: hot, fanMin: fanMin, fanMax: fanMax)
        #expect(controller.active)
        cfg.enabled = false
        let decision = controller.step(config: cfg, snapshot: hot, fanMin: fanMin, fanMax: fanMax)
        #expect(decision.action == .handBack(reason: "curve disabled"))
        #expect(!controller.active)
    }
}
