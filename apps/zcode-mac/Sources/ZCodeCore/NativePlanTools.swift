import Foundation

// MARK: - Todo list (ZCode 4.2.x `TodoWrite` / `TodoRead` parity)

/// One item of the conversation's todo list, mirroring ZCode 4.2.x's `TodoWrite` item shape.
public struct NativeTodoItem: Codable, Sendable, Equatable, Identifiable {
  public enum Status: String, Codable, Sendable {
    case pending
    case in_progress = "in_progress"
    case completed
  }

  public enum Priority: String, Codable, Sendable {
    case high, medium, low
  }

  public var id: String
  public var content: String
  public var status: Status
  public var priority: Priority?
  /// Present-tense title shown while the item is in progress (upstream `activeForm`).
  public var activeForm: String?

  public init(
    id: String = UUID().uuidString,
    content: String,
    status: Status,
    priority: Priority? = nil,
    activeForm: String? = nil
  ) {
    self.id = id
    self.content = content
    self.status = status
    self.priority = priority
    self.activeForm = activeForm
  }
}

/// Per-conversation todo list behind `TodoWrite` / `TodoRead`. In-memory only: it is re-seeded from the
/// most recent `TodoWrite` output in the conversation history at the start of every prompt, so the list
/// survives across prompts without touching ZCode-owned storage.
public final class NativeTodoTracker: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [NativeTodoItem] = []

  public init() {}

  public init(items: [NativeTodoItem]) {
    storage = items
  }

  public var current: [NativeTodoItem] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }

  public func replace(with items: [NativeTodoItem]) {
    lock.lock()
    storage = items
    lock.unlock()
  }

  // MARK: Rendering (the output format is also the seed format)

  static let headerMarker = "Todo list"
  static let lineMarker = " • ["
  static let activeFormOpen = " ‹"
  static let activeFormClose = "›"

  /// Renders the list; `header` is e.g. "Todo list updated (3: 1 in progress, 2 pending):".
  /// Lines are ` • [status] content`, plus ` ‹activeForm›` for the in-progress item, so `parse` can restore both.
  public static func render(_ items: [NativeTodoItem], header: String) -> String {
    var lines = [header]
    for item in items {
      var line = "\(lineMarker)\(item.status.rawValue)] \(item.content)"
      if item.status == .in_progress, let activeForm = item.activeForm, !activeForm.isEmpty, activeForm != item.content {
        line += "\(activeFormOpen)\(activeForm)\(activeFormClose)"
      }
      lines.append(line)
    }
    return lines.joined(separator: "\n")
  }

  static func counts(_ items: [NativeTodoItem]) -> String {
    let inProgress = items.filter { $0.status == .in_progress }.count
    let pending = items.filter { $0.status == .pending }.count
    let completed = items.filter { $0.status == .completed }.count
    return "\(items.count): \(inProgress) in progress, \(pending) pending, \(completed) completed"
  }

  /// Parses the ` • [status] content [‹activeForm›]` lines of a `TodoWrite`/`TodoRead` output; nil when it is not one.
  static func parse(_ output: String) -> [NativeTodoItem]? {
    guard output.contains(headerMarker) else { return nil }
    var items: [NativeTodoItem] = []
    for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
      guard let markerRange = line.range(of: lineMarker) else { continue }
      let rest = line[markerRange.upperBound...]
      guard let close = rest.firstIndex(of: "]") else { continue }
      guard let status = NativeTodoItem.Status(rawValue: String(rest[rest.startIndex..<close])) else { continue }
      var title = String(rest[rest.index(after: close)...]).trimmingCharacters(in: .whitespaces)
      var activeForm: String?
      if title.hasSuffix(activeFormClose), let open = title.range(of: activeFormOpen, options: .backwards) {
        activeForm = String(title[open.upperBound..<title.index(before: title.endIndex)])
        title = String(title[..<open.lowerBound])
      }
      if !title.isEmpty {
        items.append(NativeTodoItem(content: title, status: status, activeForm: activeForm))
      }
    }
    return items
  }

  /// Adopts the list from the most recent `TodoWrite` output found in `messages` (newest first).
  public func seedFromHistory(_ messages: [ChatMessage]) {
    for message in messages.reversed() {
      for call in message.toolCalls.reversed() where call.toolName == "TodoWrite" {
        if let parsed = Self.parse(call.rawOutput) {
          replace(with: parsed)
          return
        }
      }
    }
  }
}

// MARK: - Skill library (ZCode 4.2.x `Skill` parity, read-only)

public struct NativeSkillDocument: Sendable, Equatable {
  public let name: String
  public let content: String
  public let baseDirectory: String
  public let truncated: Bool
}

/// Locates installed skills' `SKILL.md` files, read-only, wherever ZCode 4.2.x keeps them.
public enum NativeSkillLibrary {
  public static let maxSkillBytes = 24_000
  public static let installedAppBundlePath = "/Applications/ZCode.app"

  private static let lock = NSLock()
  nonisolated(unsafe) private static var cachedIndex: (rootsKey: String, at: Date, names: [String])?

  /// Skill roots in lookup order. `cache/*/*/*/skills/<name>/SKILL.md` holds the installed plugin skills.
  public static func roots(
    workspacePath: String? = nil,
    home: URL = FileManager.default.homeDirectoryForCurrentUser,
    installedAppBundlePath: String = NativeSkillLibrary.installedAppBundlePath
  ) -> [URL] {
    var result: [URL] = []
    if let workspacePath, !workspacePath.isEmpty {
      result.append(URL(fileURLWithPath: workspacePath).appendingPathComponent(".agents/skills", isDirectory: true))
    }
    let zcode = home.appendingPathComponent(".zcode", isDirectory: true)
    result.append(zcode.appendingPathComponent("cli/plugins/cache", isDirectory: true))
    result.append(zcode.appendingPathComponent("cli/plugins/data", isDirectory: true))
    result.append(zcode.appendingPathComponent("native/plugins", isDirectory: true))
    result.append(
      URL(fileURLWithPath: installedAppBundlePath)
        .appendingPathComponent("Contents/Resources/glm/packages/bundled-skills/skills", isDirectory: true)
    )
    return result
  }

  /// Rejects anything that could escape a skills directory; returns the trimmed name, or nil.
  public static func validatedName(_ raw: String) -> String? {
    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, name.count <= 128,
      !name.contains("/"), !name.contains("\\"), !name.contains(".."),
      !name.hasPrefix("."), !name.hasPrefix("~"), !name.contains("\0")
    else {
      return nil
    }
    return name
  }

  /// `SKILL.md` URLs for `name` under every root that has it, in lookup order.
  public static func locations(of name: String, roots: [URL]) -> [URL] {
    guard let valid = validatedName(name) else { return [] }
    let fm = FileManager.default
    var found: [URL] = []
    for root in roots {
      // Direct layout: <root>/<name>/SKILL.md
      let direct = root.appendingPathComponent(valid, isDirectory: true).appendingPathComponent("SKILL.md")
      if fm.fileExists(atPath: direct.path) {
        found.append(direct)
        continue
      }
      // Plugin cache layout: <root>/<marketplace>/<plugin>/<version>/skills/<name>/SKILL.md
      guard let marketplaces = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
        continue
      }
      outer: for marketplace in marketplaces {
        guard let plugins = try? fm.contentsOfDirectory(at: marketplace, includingPropertiesForKeys: [.isDirectoryKey]) else {
          continue
        }
        for plugin in plugins {
          guard let versions = try? fm.contentsOfDirectory(at: plugin, includingPropertiesForKeys: [.isDirectoryKey]) else {
            continue
          }
          // Newest version directory first.
          for version in versions.sortedByVersionPath() {
            let candidate = version.appendingPathComponent("skills", isDirectory: true)
              .appendingPathComponent(valid, isDirectory: true).appendingPathComponent("SKILL.md")
            if fm.fileExists(atPath: candidate.path) {
              found.append(candidate)
              break outer
            }
          }
        }
      }
    }
    return found
  }

  /// Skill names available under `roots` (first occurrence wins for duplicates); cached briefly.
  public static func availableSkillNames(roots: [URL] = roots()) -> [String] {
    let key = roots.map(\.path).joined(separator: "\n")
    lock.lock()
    if let cached = cachedIndex, cached.rootsKey == key, Date().timeIntervalSince(cached.at) < 60 {
      lock.unlock()
      return cached.names
    }
    lock.unlock()

    let fm = FileManager.default
    var names = Set<String>()
    for root in roots {
      guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
        continue
      }
      // Skills sit at <marketplace>/<plugin>/<version>/skills/<skill>/SKILL.md (depth 6); never descend
      // into a skill's assets or a plugin's dependency trees.
      while let entry = enumerator.nextObject() {
        if enumerator.level > 7 {
          enumerator.skipDescendants()
          continue
        }
        guard let url = entry as? URL, url.lastPathComponent == "SKILL.md" else { continue }
        enumerator.skipDescendants()
        let name = url.deletingLastPathComponent().lastPathComponent
        if validatedName(name) != nil {
          names.insert(name)
        }
      }
    }
    let sorted = names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    lock.lock()
    cachedIndex = (key, Date(), sorted)
    lock.unlock()
    return sorted
  }

  public static func load(skill name: String, roots: [URL]) -> NativeSkillDocument? {
    guard validatedName(name) != nil else { return nil }
    guard let url = locations(of: name, roots: roots).first,
      let data = try? Data(contentsOf: url)
    else {
      return nil
    }
    var content = String(data: data.prefix(maxSkillBytes), encoding: .utf8) ?? ""
    var truncated = false
    if data.count > maxSkillBytes {
      truncated = true
      // Drop a possibly split trailing line so the model never sees a half instruction.
      if let lastNewline = content.lastIndex(of: "\n") {
        content = String(content[..<lastNewline])
      }
    }
    return NativeSkillDocument(
      name: name,
      content: content,
      baseDirectory: url.deletingLastPathComponent().path,
      truncated: truncated
    )
  }
}

extension Array where Element == URL {
  /// Highest version-like last path component first (`0.2.11` > `0.2.9` > `0.1.3`), non-versions last.
  func sortedByVersionPath() -> [URL] {
    sorted { lhs, rhs in
      lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedDescending
    }
  }
}

// MARK: - Execution

/// Executes the upstream tools that need no filesystem mutation or network: `TodoWrite`, `TodoRead`, `Skill`.
public enum NativePlanTools {
  public static func execute(
    request: ToolCallRequest,
    todoTracker: NativeTodoTracker?,
    workspacePath: String,
    started: Date = Date()
  ) -> NativeToolExecutionResult {
    let args = request.parsedArguments
    let tracker = todoTracker ?? NativeTodoTracker()
    switch request.name {
    case "TodoWrite":
      return runTodoWrite(args: args, tracker: tracker, started: started)
    case "TodoRead":
      let items = tracker.current
      let header = items.isEmpty
        ? "Todo list: empty. Call TodoWrite to create one."
        : "Todo list (\(NativeTodoTracker.counts(items))):"
      return result(
        tool: "TodoRead",
        summary: items.isEmpty ? "No todos" : "\(items.count) todos",
        output: items.isEmpty ? header : NativeTodoTracker.render(items, header: header),
        isError: false,
        started: started
      )
    case "Skill":
      return runSkill(args: args, workspacePath: workspacePath, started: started)
    default:
      return result(
        tool: request.name,
        summary: request.name,
        output: "Error: Unknown tool '\(request.name)'.",
        isError: true,
        started: started
      )
    }
  }

  /// Parses upstream's `TodoWrite` payload: `todos` (also `plan`/`steps`/`items`) of objects
  /// (`content|step|title|text|activeForm`, `status`, `priority`, `id`) or bare strings.
  static func parseItems(_ args: [String: Any]) -> [NativeTodoItem]? {
    guard let rawList = ["todos", "plan", "steps", "items"].compactMap({ args[$0] as? [Any] }).first else {
      return nil
    }
    var items: [NativeTodoItem] = []
    for (index, entry) in rawList.enumerated() {
      if let text = entry as? String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        items.append(NativeTodoItem(content: trimmed, status: index == 0 ? .in_progress : .pending))
        continue
      }
      guard let object = entry as? [String: Any] else { continue }
      let content = (object["content"] as? String) ?? (object["step"] as? String)
        ?? (object["title"] as? String) ?? (object["text"] as? String) ?? (object["activeForm"] as? String)
      guard let content else { continue }
      let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      items.append(
        NativeTodoItem(
          id: (object["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString,
          content: trimmed,
          status: (object["status"] as? String).flatMap(NativeTodoItem.Status.init(rawValue:)) ?? .pending,
          priority: (object["priority"] as? String).flatMap(NativeTodoItem.Priority.init(rawValue:)),
          activeForm: (object["activeForm"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
      )
    }
    return items
  }

  static func runTodoWrite(args: [String: Any], tracker: NativeTodoTracker, started: Date) -> NativeToolExecutionResult {
    guard let parsed = parseItems(args) else {
      return result(
        tool: "TodoWrite",
        summary: "Invalid todo list",
        output: "Error: Missing required parameter `todos` (array of {content, status} items).",
        isError: true,
        started: started
      )
    }
    guard !parsed.isEmpty else {
      return result(
        tool: "TodoWrite",
        summary: "Empty todo list",
        output: "Error: `todos` must contain at least one item with non-empty content.",
        isError: true,
        started: started
      )
    }

    // Exactly one item may be in progress; extras are demoted so the list stays truthful.
    var sawInProgress = false
    var demoted: [String] = []
    let items = parsed.map { item -> NativeTodoItem in
      var next = item
      if next.status == .in_progress {
        if sawInProgress {
          next.status = .pending
          demoted.append(next.content)
        } else {
          sawInProgress = true
        }
      }
      return next
    }
    tracker.replace(with: items)

    var output = NativeTodoTracker.render(items, header: "Todo list updated (\(NativeTodoTracker.counts(items))):")
    if !demoted.isEmpty {
      output += "\nNote: only one item can be in progress at a time; kept the first and set these back to pending: "
        + demoted.joined(separator: "; ")
    }
    return result(tool: "TodoWrite", summary: "\(items.count) todos", output: output, isError: false, started: started)
  }

  static func runSkill(args: [String: Any], workspacePath: String, started: Date) -> NativeToolExecutionResult {
    let rawName = ((args["skill"] as? String) ?? (args["name"] as? String) ?? "")
    guard let name = NativeSkillLibrary.validatedName(rawName) else {
      let available = NativeSkillLibrary.availableSkillNames(roots: NativeSkillLibrary.roots(workspacePath: workspacePath))
      return result(
        tool: "Skill",
        summary: rawName,
        output: "Error: Missing or invalid `skill` name."
          + (available.isEmpty ? "" : " Available skills: \(available.joined(separator: ", "))."),
        isError: true,
        started: started
      )
    }
    let roots = NativeSkillLibrary.roots(workspacePath: workspacePath)
    guard let doc = NativeSkillLibrary.load(skill: name, roots: roots) else {
      let available = NativeSkillLibrary.availableSkillNames(roots: roots)
      return result(
        tool: "Skill",
        summary: name,
        output: "Error: Skill '\(name)' not found."
          + (available.isEmpty ? " No skills are installed." : " Available skills: \(available.joined(separator: ", "))."),
        isError: true,
        started: started
      )
    }
    var output = "Skill: \(doc.name)\nBase directory: \(doc.baseDirectory)\n\n\(doc.content)"
    if let skillArgs = (args["args"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !skillArgs.isEmpty {
      output += "\n\nArguments: \(skillArgs)"
    }
    if doc.truncated {
      output += "\n\n[Skill content truncated at \(NativeSkillLibrary.maxSkillBytes) bytes; read files under the base directory for the rest.]"
    }
    return result(tool: "Skill", summary: name, output: output, isError: false, started: started)
  }

  static func result(
    tool: String,
    summary: String,
    output: String,
    isError: Bool,
    started: Date
  ) -> NativeToolExecutionResult {
    NativeToolExecutionResult(
      record: ToolCallRecord(
        toolName: tool,
        summary: summary,
        rawOutput: output,
        compactedOutput: output,
        exitCode: isError ? 1 : 0,
        durationMs: Int(Date().timeIntervalSince(started) * 1000)
      ),
      isError: isError
    )
  }
}
