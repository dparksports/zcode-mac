import Testing
import Foundation
@testable import ZCodeCore

/// Tests for the per-model live-traffic tracker. A controllable clock makes every
/// window/decay assertion deterministic.
@Suite("ModelBusynessTracker")
struct ModelBusynessTrackerTests {

  private final class Clock: @unchecked Sendable {
    var current = Date(timeIntervalSince1970: 1_700_000_000)
    func advance(_ seconds: TimeInterval) { current = current.addingTimeInterval(seconds) }
    var now: @Sendable () -> Date {
      return { [unowned self] in self.current }
    }
  }

  private let key = "zai-coding-plan:glm-5.4"

  // MARK: - Levels

  @Test("No observations is calm with no detail")
  func emptyIsCalm() {
    let tracker = ModelBusynessTracker(now: { Date() })
    let reading = tracker.reading(for: key)
    #expect(reading.level == .calm)
    #expect(reading.sampleCount == 0)
    #expect(reading.detail == "No recent requests")
  }

  @Test("One 429 is busy, two are congested")
  func rateLimitEscalation() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    tracker.record(.rateLimited(retryAfter: nil), for: key)
    #expect(tracker.reading(for: key).level == .busy)
    tracker.record(.rateLimited(retryAfter: nil), for: key)
    #expect(tracker.reading(for: key).level == .congested)
    #expect(tracker.reading(for: key).failureCount == 2)
  }

  @Test("529/5xx counts as overloaded and escalates the same way")
  func overloadedEscalation() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    tracker.record(.overloaded, for: key)
    #expect(tracker.reading(for: key).level == .busy)
    tracker.record(.overloaded, for: key)
    #expect(tracker.reading(for: key).level == .congested)
  }

  @Test("A live Retry-After overrides everything as throttled")
  func retryAfterThrottles() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    tracker.record(.rateLimited(retryAfter: 90), for: key)
    let reading = tracker.reading(for: key)
    #expect(reading.level == .throttled)
    #expect(reading.throttledUntil == clock.current.addingTimeInterval(90))
    #expect(reading.level.retryAdvised == false)

    clock.advance(95)
    #expect(tracker.reading(for: key).level == .busy, "after the wait lapses it falls back to the failure-based level")
  }

  @Test("Retry-After beyond the cap is treated as a short wait, not a quota outage")
  func retryAfterIsCapped() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    tracker.record(.rateLimited(retryAfter: 3 * 3600), for: key)
    let until = tracker.reading(for: key).throttledUntil
    #expect(until == clock.current.addingTimeInterval(ModelBusynessTracker.maxActionableRetryAfter))
  }

  // MARK: - Latency

  @Test("Fast successful streams keep the model calm")
  func fastStreamsStayCalm() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    for ttft in [0.8, 0.9, 1.0, 1.1] {
      tracker.record(.firstToken(ttft: ttft), for: key)
    }
    let reading = tracker.reading(for: key)
    #expect(reading.level == .calm)
    #expect(reading.successCount == 4)
    #expect(reading.baselineTTFT.map { $0 < 1.2 } == true)
  }

  @Test("A slow first token against a fast baseline marks busy, two mark congested")
  func slowTokensEscalate() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    for ttft in [1.0, 1.0, 1.0] { tracker.record(.firstToken(ttft: ttft), for: key) }
    #expect(tracker.reading(for: key).level == .calm)

    tracker.record(.firstToken(ttft: 6.0), for: key)
    #expect(tracker.reading(for: key).level == .busy, "one slow sample with enough history is busy")

    tracker.record(.firstToken(ttft: 9.0), for: key)
    // The EWMA has drifted upward from the slow samples, so the 9s sample is still well above it.
    #expect(tracker.reading(for: key).level == .congested)
  }

  @Test("Slow first tokens without history never escalate (not enough evidence)")
  func slowWithoutHistoryStaysCalm() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    tracker.record(.firstToken(ttft: 20.0), for: key)
    tracker.record(.firstToken(ttft: 20.0), for: key)
    #expect(tracker.reading(for: key).level == .calm)
  }

  // MARK: - Window and decay

  @Test("Observations age out of the window and the level falls back to calm")
  func windowPrunes() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    tracker.record(.rateLimited(retryAfter: nil), for: key)
    tracker.record(.overloaded, for: key)
    #expect(tracker.reading(for: key).level == .congested)

    clock.advance(ModelBusynessTracker.window + 1)
    tracker.prune()
    #expect(tracker.reading(for: key).level == .calm)
    #expect(tracker.reading(for: key).sampleCount == 0)
  }

  @Test("Models are tracked independently")
  func keysAreIndependent() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    tracker.record(.overloaded, for: key)
    tracker.record(.overloaded, for: "zai-coding-plan:glm-5.3")
    #expect(tracker.reading(for: key).level == .busy)
    #expect(tracker.reading(for: "zai-coding-plan:glm-5.3").level == .busy)
    #expect(tracker.reading(for: "anthropic:claude").level == .calm)
  }

  @Test("reset clears everything")
  func resetClears() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    tracker.record(.firstToken(ttft: 1.0), for: key)
    tracker.reset()
    #expect(tracker.reading(for: key).sampleCount == 0)
    #expect(tracker.reading(for: key).baselineTTFT == nil)
  }

  // MARK: - Formatting

  @Test("Retry-After parses delta-seconds and HTTP-date, rejects junk")
  func retryAfterParsing() {
    #expect(ModelBusynessTracker.parseRetryAfter("120") == 120)
    #expect(ModelBusynessTracker.parseRetryAfter(" 45 ") == 45)
    #expect(ModelBusynessTracker.parseRetryAfter(nil) == nil)
    #expect(ModelBusynessTracker.parseRetryAfter("") == nil)
    #expect(ModelBusynessTracker.parseRetryAfter("soon") == nil)

    let now = Date(timeIntervalSince1970: 1_700_000_000)
    // Tue, 14 Nov 2023 22:15:30 GMT = 1700000130
    let parsed = ModelBusynessTracker.parseRetryAfter("Tue, 14 Nov 2023 22:15:30 GMT", now: now)
    #expect(parsed.map { abs($0 - 130) < 1 } == true)
    // A date in the past clamps to zero rather than going negative.
    #expect(ModelBusynessTracker.parseRetryAfter("Tue, 14 Nov 2023 22:00:00 GMT", now: now) == 0)
  }

  @Test("Seconds text formats sub-10s with a decimal, then whole seconds, then minutes")
  func secondsText() {
    #expect(ModelBusynessTracker.secondsText(3.42) == "3.4s")
    #expect(ModelBusynessTracker.secondsText(47.6) == "48s")
    #expect(ModelBusynessTracker.secondsText(125) == "2m 5s")
  }

  @Test("Detail string summarises failures and latency")
  func detailString() {
    let clock = Clock()
    var tracker = ModelBusynessTracker(now: clock.now)
    for ttft in [1.0, 1.1, 1.0] { tracker.record(.firstToken(ttft: ttft), for: key) }
    tracker.record(.firstToken(ttft: 3.4), for: key)
    tracker.record(.rateLimited(retryAfter: nil), for: key)
    let detail = tracker.reading(for: key).detail
    #expect(detail.contains("1 throttled request in 15m"))
    #expect(detail.contains("TTFT 3.4s"))
    #expect(detail.contains("avg"))
  }
}
