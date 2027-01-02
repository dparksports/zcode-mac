import Foundation
import IOKit.ps

/// Minimal IOKit power-source probe backing Auto-Pilot's "keep your Mac plugged in" guidance:
/// true while the Mac is running on battery (no AC attached / battery discharging). Desktop
/// Macs report no battery sources and read as plugged in.
enum PowerSourceMonitor {
  static func isOnBattery() -> Bool {
    guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
    guard let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
      return false
    }
    for source in sources {
      guard
        let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue()
          as? [String: Any]
      else { continue }
      if let state = description[kIOPSPowerSourceStateKey] as? String,
        state == kIOPSBatteryPowerValue
      {
        return true
      }
    }
    return false
  }
}
