// Finite, read-only display-sensor CPU/notification probe. Build with:
// swiftc -O Sources/Dyad/{LidAngleSnapshot,ScreenBrightnessSnapshot}.swift tools/DisplayEnvironmentProbe.swift -o /tmp/dyad-display-probe
// /tmp/dyad-display-probe 90
import Foundation
import Darwin
@main struct Probe {
 static func main() {
  let seconds = Double(CommandLine.arguments.dropFirst().first ?? "") ?? 15
  guard seconds >= 1 && seconds <= 120 else { fputs("Duration must be 1–120 seconds\n", stderr); exit(1) }
  let queue = DispatchQueue(label: "probe.display"), lid = LidAngleSnapshot(), brightness = ScreenBrightnessSnapshot()
  var changes = 0, checks = 0
  func emit(_ fields: [String: Any]) {
   if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) { print(String(decoding: data, as: UTF8.self)); fflush(stdout) }
  }
  brightness.onChange = { queue.async { changes += 1; emit(["event": "brightness_notification", "at_ms": Int64(Date().timeIntervalSince1970*1000), "reading": brightness.read()]) } }
  var before = rusage(); getrusage(RUSAGE_SELF, &before)
  let timer = DispatchSource.makeTimerSource(queue: queue)
  timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
  timer.setEventHandler { checks += 1; emit(["at_ms": Int64(Date().timeIntervalSince1970*1000), "lid_angle": lid.read(), "screen_brightness": brightness.read()]) }
  queue.async { brightness.start(); timer.resume() }
  RunLoop.main.run(until: Date().addingTimeInterval(seconds))
  queue.sync { timer.cancel(); brightness.stop(); lid.close(); emit(["checks":checks,"brightness_callbacks":changes]) }
  var after = rusage(); getrusage(RUSAGE_SELF, &after)
  func cpu(_ x: rusage)->Double { Double(x.ru_utime.tv_sec+x.ru_stime.tv_sec)+Double(x.ru_utime.tv_usec+x.ru_stime.tv_usec)/1e6 }
  emit(["cpu_seconds":cpu(after)-cpu(before),"elapsed_s":seconds])
 }
}
