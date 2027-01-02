import Testing
import Foundation
@testable import ZCodeCore

/// Regression tests for project-switch task preservation: tool-approval gates and queued
/// prompts must stay scoped to the session that owns them, so switching projects (which
/// detaches a generating task into a background `SessionRuntime`) never cross-delivers an
/// approval decision ("Superseded") or a queued follow-up into another task.
@Suite("SessionTurnState")
struct SessionTurnStateTests {

  // MARK: - SessionApprovalGates

  @Test("Approval gates: independent sessions never supersede each other")
  mutating func approvalsFromDifferentSessionsAreIndependent() {
    var gates = SessionApprovalGates()
    let sessionA = "sess-A"
    let sessionB = "sess-B"
    let requestA = ToolApprovalRequest(id: "req-a", toolName: "Bash", summary: "run build", detail: "swift build", riskReason: "outside workspace")
    let requestB = ToolApprovalRequest(id: "req-b", toolName: "Write", summary: "write file", detail: "/tmp/x.txt", riskReason: "outside workspace")

    // A requests while detached (background), then B requests while visible.
    let supersedeA = gates.park(request: requestA, for: sessionA)
    let supersedeB = gates.park(request: requestB, for: sessionB)
    #expect(supersedeA == nil, "a fresh gate must not supersede anything")
    #expect(supersedeB == nil, "B's request must NOT deny A's parked gate (the old global-slot bug)")
    #expect(gates.request(for: sessionA) == requestA)
    #expect(gates.request(for: sessionB) == requestB)

    // Resolving B leaves A's gate untouched so the background task keeps waiting.
    let resolvedB = gates.resolve(sessionID: sessionB)
    #expect(resolvedB == requestB)
    #expect(gates.request(for: sessionA) == requestA)
    #expect(gates.request(for: sessionB) == nil)
  }

  @Test("Approval gates: same-session re-request supersedes the stale gate")
  mutating func sameSessionRerequestSupersedes() {
    var gates = SessionApprovalGates()
    let session = "sess-A"
    let first = ToolApprovalRequest(id: "req-1", toolName: "Bash", summary: "s", detail: "d", riskReason: "r")
    let second = ToolApprovalRequest(id: "req-2", toolName: "Bash", summary: "s", detail: "d", riskReason: "r")
    gates.park(request: first, for: session)
    let superseded = gates.park(request: second, for: session)
    #expect(superseded == .deny(reason: "Superseded"))
    #expect(gates.request(for: session) == second)
  }

  @Test("Approval gates: deny-all collects every parked gate for teardown")
  mutating func denyAllCollectsAllSessions() {
    var gates = SessionApprovalGates()
    let requestA = ToolApprovalRequest(id: "req-a", toolName: "Bash", summary: "s", detail: "d", riskReason: "r")
    let requestB = ToolApprovalRequest(id: "req-b", toolName: "Write", summary: "s", detail: "d", riskReason: "r")
    gates.park(request: requestA, for: "sess-A")
    gates.park(request: requestB, for: "sess-B")
    let all = gates.allRequests()
    #expect(all.count == 2)
    #expect(Set(all.map(\.sessionID)) == ["sess-A", "sess-B"])
    for (sessionID, _) in all {
      gates.clear(sessionID: sessionID)
    }
    #expect(gates.isEmpty)
  }

  // MARK: - SessionPromptQueues

  @Test("Queued prompts: per-session FIFO delivery at the owning session's turn boundary")
  mutating func queueDrainStaysWithOwner() {
    var queues = SessionPromptQueues()
    let followUpA = QueuedPrompt(text: "continue task A")
    let followUpB = QueuedPrompt(text: "continue task B")
    queues.enqueue(followUpA, for: "sess-A")
    queues.enqueue(followUpB, for: "sess-B")

    // Task B finishes first while task A is detached: B's turn must drain B's queue only —
    // the old global array delivered A's queued prompt into B's conversation here.
    #expect(queues.isEmpty(for: "sess-B") == false)
    let next = queues.dequeueFirst(for: "sess-B")
    #expect(next == followUpB)
    #expect(queues.isEmpty(for: "sess-B"))
    #expect(queues.isEmpty(for: "sess-A") == false, "A's queued prompt must survive B's turn boundary")

    // Switching back to A still finds its prompt.
    #expect(queues.prompts(for: "sess-A") == [followUpA])
  }

  @Test("Queued prompts: strip actions locate and remove by id across sessions")
  mutating func stripActionsRemoveByPromptID() {
    var queues = SessionPromptQueues()
    let followUp = QueuedPrompt(text: "send later")
    queues.enqueue(followUp, for: "sess-A")
    queues.enqueue(QueuedPrompt(text: "other session"), for: "sess-B")

    let found = queues.prompt(withID: followUp.id)
    #expect(found?.sessionID == "sess-A")
    #expect(found?.prompt == followUp)

    let removed = queues.removePrompt(withID: followUp.id)
    #expect(removed?.sessionID == "sess-A")
    #expect(removed?.prompt == followUp)
    #expect(queues.isEmpty(for: "sess-A"))
    #expect(queues.isEmpty(for: "sess-B") == false)
  }

  @Test("Queued prompts: cancelling a session's turn drops only that session's queue")
  mutating func removeAllIsSessionScoped() {
    var queues = SessionPromptQueues()
    queues.enqueue(QueuedPrompt(text: "a"), for: "sess-A")
    queues.enqueue(QueuedPrompt(text: "b"), for: "sess-B")
    queues.removeAll(for: "sess-A")
    #expect(queues.isEmpty(for: "sess-A"))
    #expect(queues.prompts(for: "sess-B").count == 1)
  }

  @Test("Queued prompts: total count and emptiness reflect all sessions")
  mutating func totalCountAndGlobalEmpty() {
    var queues = SessionPromptQueues()
    #expect(queues.totalCount == 0)
    #expect(queues.isEmpty)
    queues.enqueue(QueuedPrompt(text: "a"), for: "sess-A")
    queues.enqueue(QueuedPrompt(text: "a2"), for: "sess-A")
    queues.enqueue(QueuedPrompt(text: "b"), for: "sess-B")
    #expect(queues.totalCount == 3)
    #expect(queues.isEmpty == false)
  }
}
