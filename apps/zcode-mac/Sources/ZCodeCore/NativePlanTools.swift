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

  /// Skill roots in lookup order. The plugin cache holds installed plugins as
  /// `<marketplace>/<plugin>/<version>/`, each declaring its skills in `.zcode-plugin/plugin.json`.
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

  /// `SKILL.md` URLs for `name` under every root that has it, in lookup order (newest plugin version first).
  public static func locations(of name: String, roots: [URL]) -> [URL] {
    guard let valid = validatedName(name) else { return [] }
    return skillURLs(under: roots).filter { $0.deletingLastPathComponent().lastPathComponent == valid }
  }

  // MARK: Skill discovery

  /// Directories never descended into while looking for plugin manifests.
  static let skippedDirectoryNames: Set<String> = ["node_modules", ".git", "dist", "build", "out"]

  /// A plugin directory carries `.zcode-plugin/plugin.json` (or a legacy top-level `plugin.json`).
  static func isPluginDirectory(_ url: URL) -> Bool {
    let fm = FileManager.default
    return fm.fileExists(atPath: url.appendingPathComponent(".zcode-plugin/plugin.json").path)
      || fm.fileExists(atPath: url.appendingPathComponent("plugin.json").path)
  }

  /// Skill directories a plugin declares (`"skills": "./skills"` in its manifest; default `skills`).
  static func declaredSkillDirectories(ofPluginAt pluginDir: URL) -> [URL] {
    var relativePaths = ["skills"]
    let manifestURL = pluginDir.appendingPathComponent(".zcode-plugin/plugin.json")
    if let data = try? Data(contentsOf: manifestURL),
      let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    {
      if let single = manifest["skills"] as? String {
        relativePaths = [single]
      } else if let many = manifest["skills"] as? [String], !many.isEmpty {
        relativePaths = many
      }
    }
    return relativePaths.compactMap { raw -> URL? in
      var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if path.hasPrefix("./") { path.removeFirst(2) }
      guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("..") else { return nil }
      return pluginDir.appendingPathComponent(path, isDirectory: true)
    }
  }

  /// `<skillsDir>/<name>/SKILL.md` for every valid child directory.
  static func directSkillFiles(in skillsDir: URL) -> [URL] {
    let fm = FileManager.default
    guard let children = try? fm.contentsOfDirectory(at: skillsDir, includingPropertiesForKeys: [.isDirectoryKey]) else {
      return []
    }
    return children
      .filter { validatedName($0.lastPathComponent) != nil }
      .map { $0.appendingPathComponent("SKILL.md") }
      .filter { fm.fileExists(atPath: $0.path) }
  }

  /// Every declared `SKILL.md` under `roots`, in lookup order.
  ///
  /// ZCode 4.2.x exposes exactly the skills a plugin declares (the `skills` field of
  /// `.zcode-plugin/plugin.json`) as that directory's direct children, newest installed version only.
  /// A root that is itself a skills directory (workspace `.agents/skills`, bundled skills) contributes
  /// its direct children. Resource packs nested inside a skill — e.g. the design plugin's
  /// `skills/design/design-resources/skills/*` — are not skills.
  static func skillURLs(under roots: [URL]) -> [URL] {
    let fm = FileManager.default
    var result: [URL] = []
    for root in roots {
      if root.lastPathComponent == "skills" {
        result += directSkillFiles(in: root)
        continue
      }
      guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
        continue
      }
      var newestPluginDir: [String: URL] = [:]
      while let entry = enumerator.nextObject() {
        guard let dir = entry as? URL else { continue }
        if skippedDirectoryNames.contains(dir.lastPathComponent) {
          enumerator.skipDescendants()
          continue
        }
        guard isPluginDirectory(dir) else { continue }
        // Everything a plugin contributes is declared; nothing deeper is a skill.
        enumerator.skipDescendants()
        let pluginKey = dir.deletingLastPathComponent().path
        if let existing = newestPluginDir[pluginKey] {
          if dir.lastPathComponent.localizedStandardCompare(existing.lastPathComponent) == .orderedDescending {
            newestPluginDir[pluginKey] = dir
          }
        } else {
          newestPluginDir[pluginKey] = dir
        }
      }
      for pluginKey in newestPluginDir.keys.sorted() {
        for skillsDir in declaredSkillDirectories(ofPluginAt: newestPluginDir[pluginKey]!) {
          result += directSkillFiles(in: skillsDir)
        }
      }
    }
    return result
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

    var names = Set<String>()
    for url in skillURLs(under: roots) {
      names.insert(url.deletingLastPathComponent().lastPathComponent)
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
