import Foundation

/// Session-scoped in-flight turn state for background task continuation.
///
/// `AppViewModel` detaches a generating session into a `SessionRuntime` when the user switches
/// projects, and the stream keeps running in the background. Cross-cutting turn state — tool
/// approvals and queued follow-up prompts — used to live in single global slots on the view model,
/// which meant a background task's approval continuation could be superseded (denied with
/// "Superseded") by a different task's approval request, and its queued prompt could be drained
/// into whichever conversation happened to be visible when a turn finished. These containers make
/// that state session-scoped so switching projects never hijacks a running task's continuation.
public struct SessionApprovalGates {
  private var gates: [String: ToolApprovalRequest] = [:]

  public init() {}

  /// Parks a pending approval for exactly one session. Returns a decision for the *previous*
  /// request only when the same session somehow re-requested while one was still pending — the
  /// old continuation must then be denied so it never leaks. Requests from other sessions are
  /// stored independently and never supersede each other.
  public mutating func park(request: ToolApprovalRequest, for sessionID: String) -> ToolApprovalDecision? {
    let superseded = gates.removeValue(forKey: sessionID) != nil
    gates[sessionID] = request
    return superseded ? .deny(reason: "Superseded") : nil
  }

  /// The pending approval request for a session, if any.
  public func request(for sessionID: String) -> ToolApprovalRequest? {
    gates[sessionID]
  }

  /// Resolves and removes the gate for a session, returning the parked request so the caller can
  /// resume its continuation. Nil when the session had no pending gate.
  @discardableResult
  public mutating func resolve(sessionID: String) -> ToolApprovalRequest? {
    gates.removeValue(forKey: sessionID)
  }

  /// Removes the gate for a session without returning it (the continuation is resumed by the
  /// caller with an explicit deny decision).
  public mutating func clear(sessionID: String) {
    gates.removeValue(forKey: sessionID)
  }

  /// Removes and returns every parked gate for app-level teardown (e.g. quitting while
  /// background tasks are waiting on approvals).
  public func allRequests() -> [(sessionID: String, request: ToolApprovalRequest)] {
    gates.map { (sessionID: $0.key, request: $0.value) }
  }

  public var isEmpty: Bool { gates.isEmpty }
}

/// Per-session FIFO prompt queues: a queued follow-up stays attached to the task it was typed in
/// instead of being delivered into whichever conversation finishes a turn next.
public struct SessionPromptQueues {
  private var queues: [String: [QueuedPrompt]] = [:]

  public init() {}

  public mutating func enqueue(_ prompt: QueuedPrompt, for sessionID: String) {
    queues[sessionID, default: []].append(prompt)
  }

  /// The queued prompts belonging to one session (rendered in that task's conversation only).
  public func prompts(for sessionID: String) -> [QueuedPrompt] {
    queues[sessionID] ?? []
  }

  /// Total queued prompts across all sessions (menu-bar "N queued" style summaries).
  public var totalCount: Int {
    queues.values.reduce(0) { $0 + $1.count }
  }

  public var isEmpty: Bool { queues.isEmpty }

  /// Locates a queued prompt by id together with the session that owns it.
  public func prompt(withID id: String) -> (prompt: QueuedPrompt, sessionID: String)? {
    for (sessionID, prompts) in queues {
      if let match = prompts.first(where: { $0.id == id }) {
        return (match, sessionID)
      }
    }
    return nil
  }

  /// Removes a queued prompt by id (Send Now / Edit / Remove), returning it and its owner.
  @discardableResult
  public mutating func removePrompt(withID id: String) -> (prompt: QueuedPrompt, sessionID: String)? {
    for (sessionID, prompts) in queues {
      if let idx = prompts.firstIndex(where: { $0.id == id }) {
        var remaining = queues[sessionID] ?? []
        let removed = remaining.remove(at: idx)
        queues[sessionID] = remaining.isEmpty ? nil : remaining
        return (removed, sessionID)
      }
    }
    return nil
  }

  /// Dequeues the next prompt for a session at its turn boundary (nil when nothing is queued).
  @discardableResult
  public mutating func dequeueFirst(for sessionID: String) -> QueuedPrompt? {
    guard var list = queues[sessionID], !list.isEmpty else { return nil }
    let first = list.removeFirst()
    queues[sessionID] = list.isEmpty ? nil : list
    return first
  }

  /// Whether a specific session has nothing queued (used for turn-boundary precedence checks).
  public func isEmpty(for sessionID: String) -> Bool {
    queues[sessionID]?.isEmpty ?? true
  }

  /// Drops every queued prompt for a session (e.g. its turn was interrupted by the user).
  public mutating func removeAll(for sessionID: String) {
    queues.removeValue(forKey: sessionID)
  }
}
