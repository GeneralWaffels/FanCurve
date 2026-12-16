import Foundation
import SMCKit

// fancurved — applies the fan curve from /Library/Application Support/FanCurve/config.json.
// Runs as root via launchd. Any exit path hands the fans back to macOS.

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ msg: String) -> Never { FileHandle.standardError.write((msg + "\n").data(using: .utf8)!); exit(1) }

let hw: Hardware
do { hw = try Hardware() } catch { fail("cannot open SMC: \(error)") }

let args = CommandLine.arguments.dropFirst()

switch args.first {
case "sensors":
    print("CPU sensors (\(hw.cpuKeys.count)):", hw.cpuKeys.joined(separator: " "))
    print("GPU sensors (\(hw.gpuKeys.count)):", hw.gpuKeys.joined(separator: " "))
    let snapshot = hw.sensorSnapshot()
    for s in TempSource.allCases { print(String(format: "%-34@ %.1f °C", s.label as NSString, snapshot.temperature(s) ?? .nan)) }
    for f in hw.fans() { print("Fan \(f.id): \(Int(f.actual)) rpm (target \(Int(f.target)), range \(Int(f.min))–\(Int(f.max)), \(f.manual ? "manual" : "auto"))") }
    exit(0)

case "auto":
    hw.setAllAuto()
    print("fans returned to macOS control")
    exit(0)

case "set":
    guard let rpm = args.dropFirst().first.flatMap(Double.init) else { fail("usage: fancurved set <rpm>") }
    do { for i in 0..<hw.fanCount { try hw.setManual(fan: i, rpm: rpm) } } catch { fail("\(error)") }
    print("fans set to \(Int(rpm)) rpm — run `fancurved auto` to undo")
    exit(0)

case "run", nil:
    break

default:
    fail("usage: fancurved [run | sensors | auto | set <rpm>]")
}

// MARK: - daemon loop

let interval = 2.0
let hysteresis = 3.0          // °C below the activation point before handing back to macOS
var controller = FanController(interval: interval, hysteresis: hysteresis)

func log(_ msg: String) {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("\(f.string(from: Date())) \(msg)")
}
var lastConfigMTime: Date?
var config = Paths.loadConfig()

func handBack(_ reason: String? = nil) {
    let wasActive = controller.active
    if wasActive || hw.fans().contains(where: \.manual) {
        hw.setAllAuto()
        if wasActive { log("fans → macOS\(reason.map { " (\($0))" } ?? "")") }
    }
    controller.reset()
}

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler { handBack("signal \(sig)"); log("stopped"); exit(0) }
    src.resume()
    signalSources.append(src)
}

func reloadConfigIfChanged() {
    let mtime = (try? FileManager.default.attributesOfItem(atPath: Paths.config.path))?[.modificationDate] as? Date
    guard mtime != lastConfigMTime else { return }
    lastConfigMTime = mtime
    config = Paths.loadConfig()
    log("config loaded: enabled=\(config.enabled) source=\(config.source.rawValue) points=\(config.points.map { "\(Int($0.temp))°:\(Int($0.rpm))" })")
}

func tick() {
    reloadConfigIfChanged()
    let snapshot = hw.sensorSnapshot()
    let fans = hw.fans()
    let fanMin = fans.map(\.min).max() ?? 0
    let fanMax = fans.map(\.max).min() ?? 0

    let wasActive = controller.active
    let decision = controller.step(config: config, snapshot: snapshot, fanMin: fanMin, fanMax: fanMax)

    switch decision.action {
    case .handBack:
        if let msg = decision.logMessage { log(msg) }
        if wasActive || fans.contains(where: \.manual) { hw.setAllAuto() }
        Paths.save(decision.status)
    case .waitForSpinUp:
        if fans.contains(where: \.manual) { hw.setAllAuto() }
        Paths.save(decision.status)
    case .setManual(let rpm, _):
        do {
            for f in fans { try hw.setManual(fan: f.id, rpm: rpm) }
            if let msg = decision.logMessage { log(msg) }
            Paths.save(decision.status)
        } catch {
            handBack()
            Paths.save(DaemonStatus(updated: Date(), temp: decision.status.temp, smoothedTemp: decision.status.smoothedTemp, targetRPM: nil, mode: "error", message: "\(error)"))
        }
    }
}

try? FileManager.default.createDirectory(at: Paths.dir, withIntermediateDirectories: true)
log("fancurved started — \(hw.fanCount) fans, \(hw.cpuKeys.count) CPU sensors, \(hw.gpuKeys.count) GPU sensors")
let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now(), repeating: interval)
timer.setEventHandler(handler: tick)
timer.resume()
dispatchMain()
