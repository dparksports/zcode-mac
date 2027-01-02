import Foundation

/// Per-model live-traffic estimate derived from this app's own request outcomes.
///
/// The app cannot observe global provider load, so the tracker turns the signals it already
/// sits on — HTTP 429/529/5xx responses (with `Retry-After` when the server sends one) and
/// time-to-first-token on successful streams — into a coarse level the UI can surface so
/// users know when a retry is likely to land on lighter traffic.
///
/// Pure and date-injected: nothing here touches the network, the clock, or persistence.
public struct ModelBusynessTracker: Sendable {
  /// Coarse traffic level, ordered from lightest to heaviest.
  public enum Level: Int, Sendable, Comparable, Equatable {
    case calm = 0
    case busy = 1
    case congested = 2
    /// A server-advised `Retry-After` is still in the future — overrides every other signal.
    case throttled = 3

    public static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String {
      switch self {
      case .calm: return "Calm"
      case .busy: return "Busy"
      case .congested: return "Congested"
      case .throttled: return "Throttled"
      }
    }

    /// Whether retrying now is sensible (`calm`/`busy`) or better deferred.
    public var retryAdvised: Bool { self == .calm || self == .busy }
  }

  /// What a single request outcome told us about traffic.
  public enum Signal: Sendable, Equatable {
    /// HTTP 429 — concurrency or rate limit. `retryAfter` is the server-advised wait, if any.
    case rateLimited(retryAfter: TimeInterval?)
    /// HTTP 529 or 5xx — the provider is overloaded or having trouble.
    case overloaded
    /// A successful stream that produced its first token after `ttft` seconds.
    case firstToken(ttft: TimeInterval)
    /// A successful stream that completed (no timing info available).
    case success
  }

  public struct Observation: Sendable, Equatable {
    public let signal: Signal
    public let at: Date
    /// TTFT baseline *before* this sample was folded in, so a slow sample is judged against
    /// the model's established norm rather than a baseline it has already dragged upward.
    public let baselineAtRecord: TimeInterval?

    public init(signal: Signal, at: Date, baselineAtRecord: TimeInterval? = nil) {
      self.signal = signal
      self.at = at
      self.baselineAtRecord = baselineAtRecord
    }
  }

  /// Level for one model together with the human-facing detail behind it.
  public struct Reading: Sendable, Equatable {
    public let level: Level
    /// Absolute instant until which the server asked us to wait, if still in the future.
    public let throttledUntil: Date?
    /// Time-to-first-token of the most recent successful stream, if any.
    public let lastTTFT: TimeInterval?
    /// Exponential moving average of time-to-first-token across the window.
    public let baselineTTFT: TimeInterval?
    /// Number of 429/529/5xx outcomes inside the window.
    public let failureCount: Int
    /// Number of successful streams inside the window.
    public let successCount: Int
    public let sampleCount: Int

    /// Short tooltip-style explanation, e.g. `2 rate-limits in 15m · TTFT 3.4s vs 1.2s avg`.
    public var detail: String {
      var parts: [String] = []
      if failureCount > 0 {
        parts.append("\(failureCount) throttled request\(failureCount == 1 ? "" : "s") in \(ModelBusynessTracker.windowLabel)")
      }
      if let last = lastTTFT, let base = baselineTTFT, base > 0 {
        parts.append("TTFT \(ModelBusynessTracker.secondsText(last)) vs \(ModelBusynessTracker.secondsText(base)) avg")
      } else if sampleCount == 0 {
        parts.append("No recent requests")
      }
      return parts.joined(separator: " · ")
    }
  }

  // MARK: - Tuning

  /// Observations older than this stop influencing the level.
  public static let window: TimeInterval = 15 * 60
  public static let windowLabel = "15m"
  /// Weight of the newest sample in the TTFT running average.
  public static let ttftSmoothing: Double = 0.3
  /// A single TTFT sample above `baseline × ttftCongestedFactor` counts as congestion.
  public static let ttftCongestedFactor: Double = 2.5
  /// Below this many samples the level is `calm` unless a throttle is active (we simply don't know).
  public static let minimumSamplesForLatency = 3
  /// Retry-After values beyond this are treated as quota exhaustion rather than traffic.
  public static let maxActionableRetryAfter: TimeInterval = 10 * 60

  // MARK: - Storage

  private var observations: [String: [Observation]] = [:]
  private var ttftBaselines: [String: Double] = [:]
  public let now: @Sendable () -> Date

  public init(now: @escaping @Sendable () -> Date = { Date() }) {
    self.now = now
  }

  // MARK: - Mutating API

  /// Records one request outcome for a model. Keys should be stable, e.g. `provider:model`.
  public mutating func record(_ signal: Signal, for key: String) {
    let at = now()
    prune(now: at)
    let priorBaseline = ttftBaselines[key]
    observations[key, default: []].append(Observation(signal: signal, at: at, baselineAtRecord: priorBaseline))
    if case .firstToken(let ttft) = signal {
      ttftBaselines[key] = priorBaseline.map { $0 + (ttft - $0) * Self.ttftSmoothing } ?? ttft
    }
  }

  /// Drops observations that aged out of the window. Call from the periodic tick so
  /// levels fall back toward `calm` even when no new requests arrive.
  public mutating func prune(now: Date? = nil) {
    let cutoff = (now ?? self.now()).addingTimeInterval(-Self.window)
    for (key, list) in observations {
      let kept = list.filter { $0.at > cutoff }
      if kept.isEmpty {
        observations.removeValue(forKey: key)
        ttftBaselines.removeValue(forKey: key)
      } else {
        observations[key] = kept
      }
    }
  }

  /// Removes every observation (e.g. on credential or provider change).
  public mutating func reset() {
    observations.removeAll()
    ttftBaselines.removeAll()
  }

  // MARK: - Reading

  public func reading(for key: String) -> Reading {
    let at = now()
    let cutoff = at.addingTimeInterval(-Self.window)
    let inWindow = (observations[key] ?? []).filter { $0.at > cutoff }

    var throttledUntil: Date?
    var failures = 0
    var successes = 0
    var lastTTFT: TimeInterval?

    for obs in inWindow {
      switch obs.signal {
      case .rateLimited(let retryAfter):
        failures += 1
        if let wait = retryAfter {
          let until = obs.at.addingTimeInterval(min(wait, Self.maxActionableRetryAfter))
          if until > at && (throttledUntil == nil || until > throttledUntil!) {
            throttledUntil = until
          }
        }
      case .overloaded:
        failures += 1
      case .firstToken(let ttft):
        successes += 1
        lastTTFT = ttft
      case .success:
        successes += 1
      }
    }

    let baseline = ttftBaselines[key]

    if let until = throttledUntil, until > at {
      return Reading(level: .throttled, throttledUntil: until, lastTTFT: lastTTFT, baselineTTFT: baseline,
                     failureCount: failures, successCount: successes, sampleCount: inWindow.count)
    }

    // Latency evidence only counts once we have a meaningful number of samples. Each sample is
    // judged against the baseline that existed before it was recorded.
    let slowSamples = inWindow.filter {
      if case .firstToken(let ttft) = $0.signal, let base = $0.baselineAtRecord, base > 0 {
        return ttft > base * Self.ttftCongestedFactor
      }
      return false
    }.count

    let level: Level
    if failures >= 2 || slowSamples >= 2 {
      level = .congested
    } else if failures == 1 || (inWindow.count >= Self.minimumSamplesForLatency && slowSamples == 1) {
      level = .busy
    } else {
      level = .calm
    }

    return Reading(level: level, throttledUntil: nil, lastTTFT: lastTTFT, baselineTTFT: baseline,
                   failureCount: failures, successCount: successes, sampleCount: inWindow.count)
  }

  // MARK: - Formatting helpers

  public static func secondsText(_ seconds: TimeInterval) -> String {
    if seconds < 10 { return String(format: "%.1fs", seconds) }
    if seconds < 60 { return "\(Int(seconds.rounded()))s" }
    return "\(Int(seconds / 60))m \(Int(seconds.truncatingRemainder(dividingBy: 60).rounded()))s"
  }

  /// Parses an HTTP `Retry-After` header (delta-seconds or HTTP-date) into a wait duration
  /// relative to `now`. Returns nil for missing/unparseable/past values.
  public static func parseRetryAfter(_ raw: String?, now: Date = Date()) -> TimeInterval? {
    guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
    if let seconds = TimeInterval(raw) {
      return max(0, seconds)
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let date = formatter.date(from: raw) else { return nil }
    return max(0, date.timeIntervalSince(now))
  }
}
