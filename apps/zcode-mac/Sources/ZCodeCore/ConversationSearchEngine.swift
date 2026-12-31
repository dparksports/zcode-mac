import Foundation
import NaturalLanguage

public enum ConversationSearchMode: String, CaseIterable, Identifiable, Sendable {
  case keyword = "keyword"
  case semantic = "semantic"

  public var id: String { rawValue }
  public var displayName: String {
    switch self {
    case .keyword: return "Keyword"
    case .semantic: return "Semantic"
    }
  }
}

public enum ConversationSearchScope: String, CaseIterable, Identifiable, Sendable {
  case current = "current"
  case all = "all"

  public var id: String { rawValue }
  public var displayName: String {
    switch self {
    case .current: return "This Chat"
    case .all: return "All Chats"
    }
  }
}

public struct ConversationSearchHit: Identifiable, Hashable, Sendable {
  public let id: String
  public let sessionID: String
  public let sessionTitle: String
  public let workspacePath: String
  public let source: TaskSource
  public let messageID: String
  public let role: ChatRole
  public let snippet: String
  public let score: Double
  public let timestamp: Date
  public let isSemanticMatch: Bool
  public let matchedTerms: [String]

  public init(
    sessionID: String,
    sessionTitle: String,
    workspacePath: String,
    source: TaskSource,
    messageID: String,
    role: ChatRole,
    snippet: String,
    score: Double,
    timestamp: Date,
    isSemanticMatch: Bool,
    matchedTerms: [String] = []
  ) {
    self.id = "\(sessionID)::\(messageID)"
    self.sessionID = sessionID
    self.sessionTitle = sessionTitle
    self.workspacePath = workspacePath
    self.source = source
    self.messageID = messageID
    self.role = role
    self.snippet = snippet
    self.score = score
    self.timestamp = timestamp
    self.isSemanticMatch = isSemanticMatch
    self.matchedTerms = matchedTerms
  }
}

public struct ConversationSearchOutcome: Sendable, Equatable {
  public let hits: [ConversationSearchHit]
  public let usedSemanticFallback: Bool

  public init(hits: [ConversationSearchHit], usedSemanticFallback: Bool) {
    self.hits = hits
    self.usedSemanticFallback = usedSemanticFallback
  }
}

/// Pure-Swift + Apple `NaturalLanguage` conversation search engine supporting
/// exact keyword search and hybrid on-device semantic search across one or all sessions.
public enum ConversationSearchEngine {
  private static let stopWords: Set<String> = [
    "a", "an", "and", "are", "as", "at", "be", "by", "for", "from", "has", "have",
    "in", "is", "it", "of", "on", "or", "that", "the", "to", "was", "were", "with",
  ]

  /// Lightweight domain synonyms to boost semantic recall on code/product queries even when
  /// technical identifiers aren't present in English word embeddings.
  private static let domainConceptGroups: [[String]] = [
    ["auth", "login", "signin", "oauth", "credential", "token", "key", "password", "vault"],
    ["crash", "error", "bug", "fail", "failure", "exception", "broken", "panic", "fix"],
    ["fast", "speed", "performance", "latency", "lag", "slow", "smooth", "optimize", "memory", "ram"],
    ["scroll", "scrollbar", "minimap", "lens", "viewport", "jump", "navigate"],
    ["search", "find", "lookup", "query", "grep", "filter", "semantic", "keyword"],
    ["pdf", "ocr", "scan", "image", "vision", "document", "markdown", "md", "preview"],
    ["fork", "branch", "undo", "revert", "restore", "history", "session", "task"],
    ["release", "dmg", "build", "sign", "codesign", "commit", "push", "tag", "version"],
    ["theme", "color", "dark", "light", "ivory", "titanium", "ui", "ux", "icon"],
    ["browser", "web", "fetch", "url", "tab", "safari", "brave", "chrome", "extension"],
    ["speaker", "speak", "speech", "voice", "audio", "microphone", "dictation", "tts"],
  ]

  public static func searchInMessages(
    _ messages: [ChatMessage],
    sessionID: String,
    sessionTitle: String,
    workspacePath: String,
    source: TaskSource,
    query: String,
    mode: ConversationSearchMode,
    limit: Int = 50
  ) -> [ConversationSearchHit] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    let queryLower = trimmed.lowercased()
    let queryTerms = tokenize(trimmed)
    guard !queryTerms.isEmpty else { return [] }

    let embedding: NLEmbedding? = (mode == .semantic) ? NLEmbedding.wordEmbedding(for: .english) : nil
    let expandedConcepts: Set<String> = (mode == .semantic) ? expandConcepts(for: queryTerms, embedding: embedding) : []

    var hits: [ConversationSearchHit] = []
    for msg in messages {
      let body = searchableText(for: msg)
      guard !body.isEmpty else { continue }

      switch mode {
      case .keyword:
        if let result = scoreKeyword(body: body, queryLower: queryLower, queryTerms: queryTerms) {
          hits.append(
            ConversationSearchHit(
              sessionID: sessionID,
              sessionTitle: sessionTitle,
              workspacePath: workspacePath,
              source: source,
              messageID: msg.id,
              role: msg.role,
              snippet: extractSnippet(from: body, matching: result.anchor),
              score: result.score,
              timestamp: msg.timestamp,
              isSemanticMatch: false,
              matchedTerms: result.matchedTerms
            )
          )
        }
      case .semantic:
        if let result = scoreSemantic(
          body: body,
          queryLower: queryLower,
          queryTerms: queryTerms,
          expandedConcepts: expandedConcepts,
          embedding: embedding
        ) {
          hits.append(
            ConversationSearchHit(
              sessionID: sessionID,
              sessionTitle: sessionTitle,
              workspacePath: workspacePath,
              source: source,
              messageID: msg.id,
              role: msg.role,
              snippet: extractSnippet(from: body, matching: result.anchor),
              score: result.score,
              timestamp: msg.timestamp,
              isSemanticMatch: result.isSemantic,
              matchedTerms: result.matchedTerms
            )
          )
        }
      }
    }

    hits.sort { a, b in
      if abs(a.score - b.score) > 0.001 { return a.score > b.score }
      return a.timestamp > b.timestamp
    }
    if hits.count > limit {
      return Array(hits.prefix(limit))
    }
    return hits
  }

  /// Runs `mode` search across `messages`; if `.keyword` yields 0 hits, automatically
  /// falls back to `.semantic` and flags `usedSemanticFallback = true` when matches are found.
  public static func searchInMessagesWithFallback(
    _ messages: [ChatMessage],
    sessionID: String,
    sessionTitle: String,
    workspacePath: String,
    source: TaskSource,
    query: String,
    mode: ConversationSearchMode,
    limit: Int = 50
  ) -> ConversationSearchOutcome {
    let primary = searchInMessages(
      messages,
      sessionID: sessionID,
      sessionTitle: sessionTitle,
      workspacePath: workspacePath,
      source: source,
      query: query,
      mode: mode,
      limit: limit
    )
    if !primary.isEmpty || mode == .semantic {
      return ConversationSearchOutcome(hits: primary, usedSemanticFallback: false)
    }
    let fallback = searchInMessages(
      messages,
      sessionID: sessionID,
      sessionTitle: sessionTitle,
      workspacePath: workspacePath,
      source: source,
      query: query,
      mode: .semantic,
      limit: limit
    )
    return ConversationSearchOutcome(hits: fallback, usedSemanticFallback: !fallback.isEmpty)
  }

  /// Searches across all sessions, automatically falling back to `.semantic` when `.keyword` returns 0 hits.
  public static func searchAllSessionsWithFallback(
    nativeStore: NativeSessionStore,
    taskStore: ZCodeTaskIndexStore,
    activeSessionID: String,
    activeSessionTitle: String,
    activeWorkspacePath: String,
    activeMessages: [ChatMessage],
    query: String,
    mode: ConversationSearchMode,
    limit: Int = 60
  ) -> ConversationSearchOutcome {
    let primary = searchAllSessions(
      nativeStore: nativeStore,
      taskStore: taskStore,
      activeSessionID: activeSessionID,
      activeSessionTitle: activeSessionTitle,
      activeWorkspacePath: activeWorkspacePath,
      activeMessages: activeMessages,
      query: query,
      mode: mode,
      limit: limit
    )
    if !primary.isEmpty || mode == .semantic {
      return ConversationSearchOutcome(hits: primary, usedSemanticFallback: false)
    }
    let fallback = searchAllSessions(
      nativeStore: nativeStore,
      taskStore: taskStore,
      activeSessionID: activeSessionID,
      activeSessionTitle: activeSessionTitle,
      activeWorkspacePath: activeWorkspacePath,
      activeMessages: activeMessages,
      query: query,
      mode: .semantic,
      limit: limit
    )
    return ConversationSearchOutcome(hits: fallback, usedSemanticFallback: !fallback.isEmpty)
  }

  /// Searches across the active session, all native sessions in `~/.zcode/native/sessions.sqlite`,
  /// and read-only legacy CLI sessions in `~/.zcode/cli/db/db.sqlite`.
  public static func searchAllSessions(
    nativeStore: NativeSessionStore,
    taskStore: ZCodeTaskIndexStore,
    activeSessionID: String,
    activeSessionTitle: String,
    activeWorkspacePath: String,
    activeMessages: [ChatMessage],
    query: String,
    mode: ConversationSearchMode,
    limit: Int = 60
  ) -> [ConversationSearchHit] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    var allHits: [ConversationSearchHit] = []
    var seenSessions = Set<String>()

    if !activeMessages.isEmpty {
      seenSessions.insert(activeSessionID)
      allHits.append(
        contentsOf: searchInMessages(
          activeMessages,
          sessionID: activeSessionID,
          sessionTitle: activeSessionTitle.isEmpty ? "Current Chat" : activeSessionTitle,
          workspacePath: activeWorkspacePath,
          source: .native,
          query: trimmed,
          mode: mode,
          limit: 20
        )
      )
    }

    let nativeSessions = nativeStore.loadSessions(workspacePath: nil, limit: 120)
    for session in nativeSessions {
      guard !seenSessions.contains(session.id) else { continue }
      seenSessions.insert(session.id)
      let msgs = nativeStore.loadMessages(sessionID: session.id)
      guard !msgs.isEmpty else { continue }
      let sessionHits = searchInMessages(
        msgs,
        sessionID: session.id,
        sessionTitle: session.title,
        workspacePath: session.workspacePath,
        source: .native,
        query: trimmed,
        mode: mode,
        limit: 5
      )
      allHits.append(contentsOf: sessionHits)
    }

    let legacyTasks = taskStore.loadTasks(workspacePath: nil, limit: 60)
    for task in legacyTasks {
      guard !seenSessions.contains(task.id) else { continue }
      seenSessions.insert(task.id)
      let msgs = taskStore.loadCLISessionMessages(sessionID: task.id, limit: 60)
      guard !msgs.isEmpty else { continue }
      let sessionHits = searchInMessages(
        msgs,
        sessionID: task.id,
        sessionTitle: task.title,
        workspacePath: task.workspacePath,
        source: task.source,
        query: trimmed,
        mode: mode,
        limit: 3
      )
      allHits.append(contentsOf: sessionHits)
    }

    allHits.sort { a, b in
      if abs(a.score - b.score) > 0.001 { return a.score > b.score }
      return a.timestamp > b.timestamp
    }
    if allHits.count > limit {
      return Array(allHits.prefix(limit))
    }
    return allHits
  }

  // MARK: - Scoring Helpers

  private static func searchableText(for msg: ChatMessage) -> String {
    var chunks: [String] = []
    if !msg.text.isEmpty { chunks.append(msg.text) }
    if let reasoning = msg.reasoning, !reasoning.isEmpty { chunks.append(reasoning) }
    for seg in msg.segments {
      switch seg {
      case .text(_, let content) where !content.isEmpty && content != msg.text:
        chunks.append(content)
      case .thought(_, let thought, _) where !thought.isEmpty:
        chunks.append(thought)
      case .toolGroup(_, _, let tools):
        for tool in tools where !tool.summary.isEmpty {
          chunks.append("\(tool.toolName) \(tool.summary)")
        }
      default:
        break
      }
    }
    return chunks.joined(separator: "\n")
  }

  private static func scoreKeyword(
    body: String,
    queryLower: String,
    queryTerms: [String]
  ) -> (score: Double, anchor: String, matchedTerms: [String])? {
    let lower = body.lowercased()
    if lower.contains(queryLower) {
      let occurrences = max(1, lower.components(separatedBy: queryLower).count - 1)
      let terms = uniqueOrdered([queryLower] + queryTerms)
      return (min(1.0, 0.85 + 0.03 * Double(min(5, occurrences))), queryLower, terms)
    }
    var matchedCount = 0
    var matched: [String] = []
    for term in queryTerms {
      if lower.contains(term) {
        matchedCount += 1
        matched.append(term)
      }
    }
    guard matchedCount == queryTerms.count, let anchor = matched.first else { return nil }
    return (0.72, anchor, uniqueOrdered(matched))
  }

  private static func scoreSemantic(
    body: String,
    queryLower: String,
    queryTerms: [String],
    expandedConcepts: Set<String>,
    embedding: NLEmbedding?
  ) -> (score: Double, anchor: String, isSemantic: Bool, matchedTerms: [String])? {
    let lower = body.lowercased()

    // Exact phrase match always ranks highest
    if lower.contains(queryLower) {
      return (0.98, queryLower, false, uniqueOrdered([queryLower] + queryTerms))
    }

    let docTokens = Array(Set(tokenize(body)))
    guard !docTokens.isEmpty else { return nil }

    var totalScore = 0.0
    var matchedTermsCount = 0
    var exactMatched = 0
    var bestAnchor: String?
    var bestAnchorScore = 0.0
    var collectedTerms: [String] = []

    for qTerm in queryTerms {
      let qStem = stem(qTerm)
      if lower.contains(qTerm) {
        totalScore += 1.0
        matchedTermsCount += 1
        exactMatched += 1
        collectedTerms.append(qTerm)
        if bestAnchorScore < 1.0 {
          bestAnchor = qTerm
          bestAnchorScore = 1.0
        }
        continue
      }

      let stemMatches = docTokens.filter { stem($0) == qStem }
      if !stemMatches.isEmpty, let matchToken = stemMatches.first {
        totalScore += 0.86
        matchedTermsCount += 1
        collectedTerms.append(contentsOf: stemMatches)
        if bestAnchorScore < 0.86 {
          bestAnchor = matchToken
          bestAnchorScore = 0.86
        }
        continue
      }

      // Check domain concept expansion or NLEmbedding cosine similarity
      var bestSim = 0.0
      var bestDocWord: String?
      var allSemanticWords: [String] = []

      for dTok in docTokens {
        if expandedConcepts.contains(dTok) {
          let sim = 0.76
          allSemanticWords.append(dTok)
          if sim > bestSim {
            bestSim = sim
            bestDocWord = dTok
          }
          continue
        }

        if let embedding {
          let dist = embedding.distance(between: qTerm, and: dTok, distanceType: .cosine)
          // NLEmbedding cosine distance is in [0, 2]; < 0.85 indicates meaningful semantic proximity
          if dist.isFinite && dist < 0.85 {
            let sim = max(0, 1.0 - dist)
            if sim >= 0.32 {
              allSemanticWords.append(dTok)
            }
            if sim > bestSim {
              bestSim = sim
              bestDocWord = dTok
            }
          }
        }

        if qTerm.count >= 4 && dTok.count >= 4 {
          let dice = trigramDice(qTerm, dTok)
          if dice >= 0.45 {
            allSemanticWords.append(dTok)
            if dice * 0.85 > bestSim {
              bestSim = dice * 0.85
              bestDocWord = dTok
            }
          }
        }
      }

      if bestSim >= 0.32, let word = bestDocWord {
        totalScore += bestSim
        matchedTermsCount += 1
        collectedTerms.append(contentsOf: allSemanticWords)
        if bestSim > bestAnchorScore {
          bestAnchorScore = bestSim
          bestAnchor = word
        }
      }
    }

    guard matchedTermsCount > 0, let anchor = bestAnchor else { return nil }
    let coverage = Double(matchedTermsCount) / Double(queryTerms.count)
    let avgSim = totalScore / Double(queryTerms.count)
    let finalScore = avgSim * (0.55 + 0.45 * coverage)
    guard finalScore >= 0.28 else { return nil }
    let isSemantic = exactMatched < queryTerms.count
    return (min(0.96, finalScore), anchor, isSemantic, uniqueOrdered(collectedTerms))
  }

  private static func uniqueOrdered(_ items: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for item in items where !item.isEmpty {
      let key = item.lowercased()
      if seen.insert(key).inserted {
        out.append(item)
      }
    }
    return out
  }

  private static func expandConcepts(for terms: [String], embedding: NLEmbedding?) -> Set<String> {
    var expanded = Set<String>()
    let termStems = Set(terms.map(stem))
    for group in domainConceptGroups {
      let groupSet = Set(group)
      let groupStems = Set(group.map(stem))
      if !groupSet.isDisjoint(with: terms) || !groupStems.isDisjoint(with: termStems) {
        expanded.formUnion(group)
      }
    }
    if let embedding {
      for term in terms {
        let neighbors = embedding.neighbors(for: term, maximumCount: 6, distanceType: .cosine)
        for (word, dist) in neighbors where dist < 0.78 {
          expanded.insert(word.lowercased())
        }
      }
    }
    return expanded
  }

  private static func tokenize(_ text: String) -> [String] {
    // Split camelCase boundaries so `scrollController` yields `scroll` and `controller`
    var separated = ""
    separated.reserveCapacity(text.count + 16)
    var prevWasLower = false
    for ch in text {
      if ch.isUppercase && prevWasLower {
        separated.append(" ")
      }
      separated.append(ch.lowercased())
      prevWasLower = ch.isLowercase
    }

    let raw = separated.components(separatedBy: CharacterSet.alphanumerics.inverted)
    let filtered = raw.filter { $0.count >= 2 && !stopWords.contains($0) }
    return filtered.isEmpty ? raw.filter { !$0.isEmpty } : filtered
  }

  private static func stem(_ word: String) -> String {
    guard word.count > 4 else { return word }
    let suffixes = ["ing", "ed", "ies", "es", "s", "tion", "ment", "ness", "ly", "er", "or"]
    for suffix in suffixes {
      if word.hasSuffix(suffix) && word.count - suffix.count >= 3 {
        if suffix == "ies" {
          return String(word.dropLast(3)) + "y"
        }
        return String(word.dropLast(suffix.count))
      }
    }
    return word
  }

  private static func trigramDice(_ a: String, _ b: String) -> Double {
    let aGrams = trigrams(a)
    let bGrams = trigrams(b)
    guard !aGrams.isEmpty, !bGrams.isEmpty else { return 0 }
    let overlap = aGrams.intersection(bGrams).count
    return (2.0 * Double(overlap)) / Double(aGrams.count + bGrams.count)
  }

  private static func trigrams(_ s: String) -> Set<String> {
    let chars = Array(s)
    guard chars.count >= 3 else { return [s] }
    var out = Set<String>()
    for i in 0...(chars.count - 3) {
      out.insert(String(chars[i..<(i + 3)]))
    }
    return out
  }

  private static func extractSnippet(from text: String, matching anchor: String, radius: Int = 64) -> String {
    let singleLine = text
      .replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)

    guard let range = singleLine.range(of: anchor, options: .caseInsensitive) else {
      return String(singleLine.prefix(140))
    }

    let start = singleLine.index(range.lowerBound, offsetBy: -radius, limitedBy: singleLine.startIndex) ?? singleLine.startIndex
    let end = singleLine.index(range.upperBound, offsetBy: radius, limitedBy: singleLine.endIndex) ?? singleLine.endIndex
    let prefix = start > singleLine.startIndex ? "…" : ""
    let suffix = end < singleLine.endIndex ? "…" : ""
    return "\(prefix)\(singleLine[start..<end])\(suffix)"
  }
}
