import Testing
import Foundation
@testable import ZCodeCore

/// Tests for the Coding Plan peak-hours calculator (Mon–Fri 14:00–18:00 SGT at the
/// standard credit rate; off-peak everything else at 50% with higher concurrency).
/// All instants are constructed from explicit calendar components so the tests are
/// deterministic regardless of the machine's timezone or clock.
@Suite("PeakHoursCalculator")
struct PeakHoursCalculatorTests {

  // MARK: - Helpers

  /// Builds an instant from wall-clock components in the given timezone.
  private func instant(
    _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0,
    timeZone identifier: String = "Asia/Singapore"
  ) -> Date {
    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = day
    components.hour = hour
    components.minute = minute
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: identifier)!
    return calendar.date(from: components)!
  }

  // 2025 reference week: Jan 6 = Monday … Jan 12 = Sunday.

  // MARK: - Peak window detection

  @Test("Weekday 14:00–17:59 SGT is peak")
  func weekdayAfternoonIsPeak() {
    let calendar = PeakHoursCalculator.singaporeCalendar()
    // Tue Jan 7 2025: every hour inside the window is peak, including the boundaries.
    for hour in [14, 15, 16, 17] {
      let date = calendar.date(from: DateComponents(year: 2025, month: 1, day: 7, hour: hour, minute: hour == 17 ? 59 : 0))!
      #expect(PeakHoursCalculator.isPeakHour(for: date), "expected peak at \(hour):\(hour == 17 ? 59 : 0) SGT Tuesday")
    }
  }

  @Test("Weekday mornings, evenings, and 18:00 sharp are off-peak")
  func weekdayOutsideWindowIsOffPeak() {
    let calendar = PeakHoursCalculator.singaporeCalendar()
    for (hour, minute) in [(0, 0), (13, 59), (18, 0), (23, 59)] {
      let date = calendar.date(from: DateComponents(year: 2025, month: 1, day: 7, hour: hour, minute: minute))!
      #expect(!PeakHoursCalculator.isPeakHour(for: date), "expected off-peak at Tue \(hour):\(minute) SGT")
    }
  }

  @Test("Weekends are always off-peak, even 14:00–18:00")
  func weekendsAreOffPeak() {
    let calendar = PeakHoursCalculator.singaporeCalendar()
    // Sat Jan 4 & Sun Jan 5 2025 at 15:00 (inside weekday peak hours).
    for day in [4, 5] {
      let date = calendar.date(from: DateComponents(year: 2025, month: 1, day: day, hour: 15))!
      #expect(!PeakHoursCalculator.isPeakHour(for: date), "expected off-peak on weekend day \(day) at 15:00 SGT")
    }
  }

  @Test("Fixed Asia/Singapore window regardless of device timezone representation")
  func timezoneIndependentEvaluation() {
    // 2025-01-07 07:00 UTC == 15:00 SGT (Tuesday) → peak.
    let utcPeakEquivalent = instant(2025, 1, 7, 7, 0, timeZone: "UTC")
    #expect(PeakHoursCalculator.isPeakHour(for: utcPeakEquivalent))
    // 2025-01-07 05:59 UTC == 13:59 SGT → off-peak (also proves the +8 offset).
    let utcJustBefore = instant(2025, 1, 7, 5, 59, timeZone: "UTC")
    #expect(!PeakHoursCalculator.isPeakHour(for: utcJustBefore))
    // 2025-01-07 10:01 UTC == 18:01 SGT → off-peak (window ended).
    let utcJustAfter = instant(2025, 1, 7, 10, 1, timeZone: "UTC")
    #expect(!PeakHoursCalculator.isPeakHour(for: utcJustAfter))
  }

  // MARK: - Next transition

  @Test("Next transition from mid-peak is 18:00 the same day (leaving peak)")
  func midPeakTransition() {
    let friday17 = instant(2025, 1, 3, 17, 0) // Fri Jan 3 2025
    let next = PeakHoursCalculator.nextTransition(after: friday17)
    #expect(next != nil)
    #expect(next?.entersPeak == false)
    #expect(next?.date == instant(2025, 1, 3, 18, 0))
  }

  @Test("Next transition from Friday evening skips the weekend to Monday 14:00 (entering peak)")
  func fridayEveningSkipsWeekend() {
    let fridayEvening = instant(2025, 1, 3, 18, 30)
    let next = PeakHoursCalculator.nextTransition(after: fridayEvening)
    #expect(next != nil)
    #expect(next?.entersPeak == true)
    #expect(next?.date == instant(2025, 1, 6, 14, 0)) // Mon Jan 6 2025
  }

  @Test("Next transition from Saturday noon skips fake weekend boundaries")
  func saturdayNoonFindsMondayPeakStart() {
    let saturdayNoon = instant(2025, 1, 4, 12, 0)
    let next = PeakHoursCalculator.nextTransition(after: saturdayNoon)
    #expect(next?.date == instant(2025, 1, 6, 14, 0))
    #expect(next?.entersPeak == true)
  }

  @Test("Next transition from exactly 14:00 is 18:00 the same day (boundaries are forward-looking)")
  func exactBoundaryIsForwardLooking() {
    let mondayTwoPm = instant(2025, 1, 6, 14, 0)
    let next = PeakHoursCalculator.nextTransition(after: mondayTwoPm)
    #expect(next?.date == instant(2025, 1, 6, 18, 0))
    #expect(next?.entersPeak == false)
  }

  // MARK: - Model multipliers

  @Test("Canonical GLM multipliers match the published peak/off-peak rates")
  func canonicalMultipliers() {
    let glm54 = PeakHoursCalculator.multipliers(forModel: "GLM-5.4")
    #expect(glm54?.peak == 2.0)
    #expect(glm54?.offPeak == 0.67)
    let glm53 = PeakHoursCalculator.multipliers(forModel: "GLM-5.3")
    #expect(glm53?.peak == 3.0)
    #expect(glm53?.offPeak == 1.0)
    let flash = PeakHoursCalculator.multipliers(forModel: "GLM-5.3-Flash")
    #expect(flash?.peak == 1.2)
    #expect(flash?.offPeak == 0.6)
  }

  @Test("Flash never inherits the GLM-5.3 multipliers and matching is case-insensitive")
  func flashBeforePlainFiveThree() {
    #expect(PeakHoursCalculator.multipliers(forModel: "glm-5.3-flash")?.peak == 1.2)
    #expect(PeakHoursCalculator.multipliers(forModel: "glm-5.3-flash")?.offPeak == 0.6)
    #expect(PeakHoursCalculator.multipliers(forModel: "glm-5.4")?.peak == 2.0)
  }

  @Test("Non-GLM models have no period pricing")
  func nonGLMHasNoMultipliers() {
    #expect(PeakHoursCalculator.multipliers(forModel: "claude-sonnet-4-20250514") == nil)
    #expect(PeakHoursCalculator.multipliers(forModel: "gpt-4.1") == nil)
  }

  @Test("Current multiplier follows the peak state at evaluation time")
  func currentMultiplierFollowsPeakState() {
    // Tue 15:00 SGT → peak; Sat 15:00 SGT → off-peak.
    let tuesdayPeak = instant(2025, 1, 7, 15, 0)
    let saturdayOffPeak = instant(2025, 1, 4, 15, 0)
    #expect(PeakHoursCalculator.quotaMultiplier(forModel: "GLM-5.4", at: tuesdayPeak) == 2.0)
    #expect(PeakHoursCalculator.quotaMultiplier(forModel: "GLM-5.4", at: saturdayOffPeak) == 0.67)
    #expect(PeakHoursCalculator.quotaMultiplier(forModel: "GLM-5.3", at: tuesdayPeak) == 3.0)
    #expect(PeakHoursCalculator.quotaMultiplier(forModel: "GLM-5.3-Flash", at: saturdayOffPeak) == 0.6)
    #expect(PeakHoursCalculator.quotaMultiplier(forModel: "claude-sonnet-4-20250514", at: tuesdayPeak) == nil)
  }

  // MARK: - Formatting

  @Test("Multiplier chips render without trailing zeros")
  func multiplierChipFormatting() {
    #expect(PeakHoursCalculator.multiplierChip(isPeak: true, peak: 2.0, offPeak: 0.67) == "2×")
    #expect(PeakHoursCalculator.multiplierChip(isPeak: false, peak: 2.0, offPeak: 0.67) == "0.67×")
    #expect(PeakHoursCalculator.multiplierChip(isPeak: true, peak: 1.2, offPeak: 0.6) == "1.2×")
    #expect(PeakHoursCalculator.multiplierChip(isPeak: false, peak: 3.0, offPeak: 1.0) == "1×")
    #expect(PeakHoursCalculator.multiplierDisplay(current: 3.0) == "3× quota now")
  }

  @Test("Countdown text formats days, hours, and minutes")
  func countdownFormatting() {
    let now = instant(2025, 1, 6, 10, 0)
    #expect(PeakHoursCalculator.countdownText(from: now, to: instant(2025, 1, 6, 13, 24)) == "3h 24m")
    #expect(PeakHoursCalculator.countdownText(from: now, to: instant(2025, 1, 8, 14, 0)) == "2d 4h")
    #expect(PeakHoursCalculator.countdownText(from: now, to: instant(2025, 1, 6, 10, 45)) == "45m")
    // Past dates clamp to zero duration.
    #expect(PeakHoursCalculator.countdownText(from: now, to: instant(2025, 1, 6, 9, 0)) == "1m")
  }

  @Test("Singapore time string formats weekday and clock time in SGT")
  func singaporeTimeFormatting() {
    // Fri Jan 3 2025 18:00 SGT — formatted through the SGT clock even if the host
    // timezone differs (the date is built in SGT, so the label must round-trip).
    let fridaySixPm = instant(2025, 1, 3, 18, 0)
    #expect(PeakHoursCalculator.singaporeTimeString(for: fridaySixPm) == "Fri 18:00")
  }

  @Test("Window description documents the schedule")
  func windowDescriptionMentionsSchedule() {
    #expect(PeakHoursCalculator.windowDescription.contains("Mon–Fri"))
    #expect(PeakHoursCalculator.windowDescription.contains("14:00–18:00"))
    #expect(PeakHoursCalculator.windowDescription.contains("50%"))
  }
}
