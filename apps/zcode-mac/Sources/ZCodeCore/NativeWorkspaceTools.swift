import Foundation

// MARK: - Tool Schema Definition

public struct NativeToolDefinition: Sendable {
  public let name: String
  public let description: String
  public let parametersSchema: [String: AnySendableValue]
  public let isReadOnly: Bool

  public init(
    name: String,
    description: String,
    parametersSchema: [String: AnySendableValue],
    isReadOnly: Bool
  ) {
    self.name = name
    self.description = description
    self.parametersSchema = parametersSchema
    self.isReadOnly = isReadOnly
  }

  public func toAnthropicDict(cacheControl: Bool = false) -> [String: Any] {
    var dict: [String: Any] = [
      "name": name,
      "description": description,
      "input_schema": AnySendableValue.object(parametersSchema).toJSONObject(),
    ]
    if cacheControl {
      dict["cache_control"] = ["type": "ephemeral"]
    }
    return dict
  }

  public func toOpenAIDict() -> [String: Any] {
    [
      "type": "function",
      "function": [
        "name": name,
        "description": description,
        "parameters": AnySendableValue.object(parametersSchema).toJSONObject(),
      ],
    ]
  }
}

/// Strictly Sendable JSON value representation for Swift 6 concurrency safety.
public enum AnySendableValue: Sendable, Equatable {
  case string(String)
  case int(Int)
  case bool(Bool)
  case array([AnySendableValue])
  case object([String: AnySendableValue])

  public func toJSONObject() -> Any {
    switch self {
    case .string(let s): return s
    case .int(let i): return i
    case .bool(let b): return b
    case .array(let a): return a.map { $0.toJSONObject() }
    case .object(let o): return o.mapValues { $0.toJSONObject() }
    }
  }
}

// MARK: - Bash Safety Classifier

public enum BashSafetyClassifier {
  private static let destructivePatterns: [(pattern: String, reason: String)] = [
    (#"(?:^|[;&|]\s*)rm\s+-[a-zA-Z]*(?:r[a-zA-Z]*f|f[a-zA-Z]*r)[a-zA-Z]*\s+(?:/\*?|~/?|\$HOME/?|\*)(?:\s|$|[;&|])"#, "Destructive recursive delete targeting root or home directory"),
    (#"(?:^|[;&|]\s*)sudo\s+"#, "Privileged sudo commands are blocked in automated agent turns"),
    (#"\bmkfs(\.[a-z0-9]+)?\b"#, "Filesystem formatting commands are blocked"),
    (#"\bdiskutil\s+erase"#, "Disk erase commands are blocked"),
    (#"\bdd\s+if="#, "Raw block-device dd commands are blocked"),
    (#":\(\)\s*\{\s*:\|:\&\s*\};:"#, "Fork bomb blocked"),
    (#"\b(shutdown|reboot|halt)\b"#, "System power commands are blocked"),
  ]

  private static let readOnlyBinaries: Set<String> = [
    "ls", "pwd", "cat", "head", "tail", "wc", "stat", "file",
    "grep", "egrep", "fgrep", "rg", "sort", "uniq", "cut", "tr",
    "tree", "du", "df", "uname", "sw_vers", "which", "whoami", "date", "echo",
  ]

  private static let readOnlyGitSubcommands: Set<String> = [
    "status", "log", "diff", "show", "branch", "rev-parse", "ls-files",
    "describe", "tag", "remote", "blame", "shortlog", "config",
  ]

  private static let riskyPatterns: [(pattern: String, reason: String)] = [
    (#"(?:^|[;&|]\s*)rm\s+"#, "Deletes files or directories"),
    (#"(?:^|[;&|]\s*)git\s+(?:push|reset|clean|rebase)\b"#, "Modifies git history, working tree, or remote branch"),
    (#"(?:^|[;&|]\s*)git\s+checkout\s+--"#, "Discards uncommitted file changes"),
    (#"(?:^|[;&|]\s*)git\s+branch\s+-D\b"#, "Force-deletes a git branch"),
    (#"\b(?:curl|wget)\b[^|]*\|\s*(?:sh|bash|zsh)\b"#, "Pipes remote script directly into a shell"),
    (#"(?:^|[;&|]\s*)(?:chmod|chown|chflags)\s+"#, "Changes filesystem permissions or ownership"),
    (#"(?:^|[;&|]\s*)(?:kill|pkill|killall)\s+"#, "Terminates running processes"),
    (#"(?:^|[;&|]\s*)(?:npm|pnpm)\s+publish\b"#, "Publishes a package to a remote registry"),
    (#"(?:^|[;&|]\s*)brew\s+(?:uninstall|remove)\b"#, "Uninstalls system packages"),
    (#"(?:^|[;&|]\s*)(?:launchctl|defaults\s+delete)\b"#, "Modifies macOS system services or preferences"),
  ]

  /// Returns a human-readable reason if the command is considered catastrophically destructive.
  public static func destructiveReason(for command: String) -> String? {
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    for (pattern, reason) in destructivePatterns {
      if trimmed.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
        return reason
      }
    }
    return nil
  }

  /// Returns a human-readable risk reason for commands that should prompt in Autonomous mode.
  public static func riskyReason(for command: String) -> String? {
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    if let destructive = destructiveReason(for: trimmed) {
      return destructive
    }
    for (pattern, reason) in riskyPatterns {
      if trimmed.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
        return reason
      }
    }
    return nil
  }

  /// Conservative read-only classifier used for `.plan` mode and read-only parallel wave batching.
  public static func isReadOnlyCommand(_ command: String) -> Bool {
    let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    // Reject shell redirections, command substitution, subshells, or backgrounding.
    if trimmed.contains(">") || trimmed.contains("$(") || trimmed.contains("`") || trimmed.contains("\n") {
      return false
    }

    // Allow simple pipelines / `&&` chains only if EVERY segment is strictly read-only.
    let segments = trimmed
      .replacingOccurrences(of: "&&", with: "|")
      .split(separator: "|", omittingEmptySubsequences: true)
    guard !segments.isEmpty else { return false }

    for rawSegment in segments {
      let segment = rawSegment.trimmingCharacters(in: .whitespaces)
      if segment.contains(";") || segment.contains("&") { return false }
      let tokens = segment.split(whereSeparator: { $0.isWhitespace }).map(String.init)
      guard let first = tokens.first else { return false }
      let base = URL(fileURLWithPath: first).lastPathComponent

      if base == "git" {
        guard let sub = tokens.dropFirst().first(where: { !$0.hasPrefix("-") }) else { return false }
        guard readOnlyGitSubcommands.contains(sub) else { return false }
        // Guard against mutating flags on branch/tag/remote/config
        if sub == "branch" || sub == "tag" || sub == "remote" || sub == "config" {
          let mutatingFlags = ["-d", "-D", "-m", "-M", "--delete", "--set", "--unset", "add", "remove", "set-url", "rename"]
          if tokens.contains(where: { mutatingFlags.contains($0) }) { return false }
        }
        continue
      }

      if base == "find" {
        let unsafeFind = ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fls"]
        if tokens.contains(where: { unsafeFind.contains($0) }) { return false }
        continue
      }

      if base == "sed" {
        if tokens.contains("-i") || tokens.contains(where: { $0.hasPrefix("-i") }) { return false }
        continue
      }

      if readOnlyBinaries.contains(base) {
        continue
      }

      return false
    }
    return true
  }
}

// MARK: - Native Workspace Tools

public struct NativeToolExecutionResult: Sendable {
  public let record: ToolCallRecord
  public let isError: Bool

  public init(record: ToolCallRecord, isError: Bool) {
    self.record = record
    self.isError = isError
  }
}

public enum NativeWorkspaceTools {
  private static let maxReadBytes = 24_000
  private static let maxSearchFileBytes = 1_000_000
  private static let skippedDirectories: Set<String> = [
    ".git", ".zcode", "node_modules", ".build", ".swiftpm", "dist", "build", "out",
    ".next", "target", "__pycache__", ".venv", ".e2e-cache", ".e2e-artifacts",
  ]

  /// Returns tool definitions permitted for the active interaction mode and token optimization mode.
  public static func definitions(
    for mode: AgentInteractionMode,
    tokenMode: TokenOptimizationMode = .saver,
    includeAgentTool: Bool = false,
    allowedToolNames: Set<String>? = nil
  ) -> [NativeToolDefinition] {
    var readOnlyTools: [NativeToolDefinition] = [
      NativeToolDefinition(
        name: "Read",
        description: tokenMode == .saver
          ? "Read a file in the workspace. For text files, returns 1-based line numbers (use offset/limit as line range; prefer Outline first for large source files). For `.pdf` files, extracts embedded text via PDFKit with automatic on-device Vision OCR fallback for scanned pages (use offset as 1-based start page and limit as max pages). For image files (`.png`, `.jpg`, `.heic`, `.tiff`, `.webp`, `.bmp`, `.gif`), runs on-device Apple Vision OCR."
          : "Read a file in the workspace. For text files, returns 1-based line numbers (use offset/limit as line range). For `.pdf` files, extracts embedded text via PDFKit with automatic on-device Vision OCR fallback for scanned pages (use offset as 1-based start page and limit as max pages). For image files (`.png`, `.jpg`, `.heic`, `.tiff`, `.webp`, `.bmp`, `.gif`), runs on-device Apple Vision OCR.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "file_path": .object(["type": .string("string"), "description": .string("The absolute path to the file to read (a path inside the workspace may also be relative).")]),
            "offset": .object(["type": .string("integer"), "description": .string("1-based starting line number (default 1).")]),
            "limit": .object(["type": .string("integer"), "description": .string("Maximum number of lines to return (default 200, max 800).")]),
          ]),
          "required": .array([.string("file_path")]),
        ],
        isReadOnly: true
      ),
      NativeToolDefinition(
        name: "Outline",
        description: "Extract structural symbols (types, functions, methods, headings, JSON keys) and line numbers from a file. Uses 80-90% fewer tokens than Read.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "path": .object(["type": .string("string"), "description": .string("Relative file path inside the workspace.")]),
          ]),
          "required": .array([.string("path")]),
        ],
        isReadOnly: true
      ),
      NativeToolDefinition(
        name: "Glob",
        description: "Find files in the workspace matching a glob pattern (e.g. '**/*.swift', 'docs/*.md', 'TODO*'). Automatically ignores .git, node_modules, and build directories.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "pattern": .object(["type": .string("string"), "description": .string("Glob pattern to match workspace-relative file paths.")]),
            "path": .object(["type": .string("string"), "description": .string("Optional relative subdirectory to search inside.")]),
            "offset": .object(["type": .string("integer"), "description": .string("Optional match offset for paging when results hit limit (default 0).")]),
            "limit": .object(["type": .string("integer"), "description": .string("Max results to return (default 100).")]),
          ]),
          "required": .array([.string("pattern")]),
        ],
        isReadOnly: true
      ),
      NativeToolDefinition(
        name: "Grep",
        description: "Search file contents in the workspace using a regular expression or literal string. Returns matching file:line:text entries. Workspace-wide searches ignore .git, .zcode, node_modules, and build directories; pass an explicit path (e.g. '.zcode/scratch') to search inside them.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "pattern": .object(["type": .string("string"), "description": .string("Regex or literal text pattern to search for.")]),
            "offset": .object(["type": .string("integer"), "description": .string("Optional match offset for paging when results hit limit (default 0).")]),
            "path": .object(["type": .string("string"), "description": .string("Optional relative file or subdirectory to search.")]),
            "glob": .object(["type": .string("string"), "description": .string("Optional file glob filter (e.g. '*.swift', '*.md').")]),
            "case_insensitive": .object(["type": .string("boolean"), "description": .string("Case-insensitive match (default false).")]),
            "limit": .object(["type": .string("integer"), "description": .string("Maximum matches to return (default 60).")]),
          ]),
          "required": .array([.string("pattern")]),
        ],
        isReadOnly: true
      ),
      NativeToolDefinition(
        name: "WebFetch",
        description: "Fetch an HTTP(S) URL natively (zero curl/Node), strip HTML scripts/styles to Markdown, return explicit HTTP status / Content-Type / byte count, detect Cloudflare/403/429 challenges, and spill oversized bodies to .zcode/compact/.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "url": .object(["type": .string("string"), "description": .string("Target http:// or https:// URL to fetch.")]),
            "timeout_seconds": .object(["type": .string("integer"), "description": .string("Optional timeout in seconds (default 25, max 60).")]),
          ]),
          "required": .array([.string("url")]),
        ],
        isReadOnly: true
      ),
    ] + planTools(availableSkills: NativeSkillLibrary.availableSkillNames())

    let bashTool = NativeToolDefinition(
      name: "Bash",
      description: mode == .plan
        ? "Run a strictly read-only shell inspection command (e.g. git status, git log, git diff, ls) inside the workspace."
        : "Run a shell command (/bin/zsh) inside the workspace directory. Output is automatically compacted in Token Saver mode.",
      parametersSchema: [
        "type": .string("object"),
        "properties": .object([
          "command": .object(["type": .string("string"), "description": .string("Shell command to execute.")]),
          "timeout_seconds": .object(["type": .string("integer"), "description": .string("Optional timeout in seconds (default 45, max 120).")]),
        ]),
        "required": .array([.string("command")]),
      ],
      isReadOnly: mode == .plan
    )

    let mutationTools: [NativeToolDefinition] = [
      NativeToolDefinition(
        name: "Edit",
        description: "Replace an exact string occurrence inside a workspace file. Multiple Edit calls targeting disjoint files execute in parallel in Token Saver mode.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "file_path": .object(["type": .string("string"), "description": .string("The absolute path to the file (a path inside the workspace may also be relative).")]),
            "old_string": .object(["type": .string("string"), "description": .string("The text to replace.")]),
            "new_string": .object(["type": .string("string"), "description": .string("The text to replace it with (must be different from old_string).")]),
            "replace_all": .object(["type": .string("boolean"), "description": .string("Replace all occurrences of old_string (default false).")]),
          ]),
          "required": .array([.string("file_path"), .string("old_string"), .string("new_string")]),
        ],
        isReadOnly: false
      ),
      NativeToolDefinition(
        name: "Write",
        description: "Create or overwrite a text file inside the workspace (creates parent directories automatically).",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "file_path": .object(["type": .string("string"), "description": .string("The absolute path to the file (a path inside the workspace may also be relative).")]),
            "content": .object(["type": .string("string"), "description": .string("Full UTF-8 file contents to write.")]),
          ]),
          "required": .array([.string("file_path"), .string("content")]),
        ],
        isReadOnly: false
      ),
    ]

    let agentTool = NativeToolDefinition(
      name: "Agent",
      description: "Spawn a focused subagent to handle a subtask concurrently. Multiple read-only Agent calls (e.g. Explore, Code Search) run in parallel in a single wave. Each subagent persists its history and reports back only when finished.",
      parametersSchema: [
        "type": .string("object"),
        "properties": .object([
          "prompt": .object(["type": .string("string"), "description": .string("Clear task description for the subagent, including what to return.")]),
          "description": .object(["type": .string("string"), "description": .string("Short 2-6 word title for the subagent run.")]),
          "subagent_type": .object(["type": .string("string"), "description": .string("Subagent profile name (e.g. 'Explore', 'Code Search', 'general-purpose', or a profile from ~/.zcode/cli/agents).")]),
          "model": .object(["type": .string("string"), "description": .string("Optional model override. Omit to inherit the profile or parent model.")]),
        ]),
        "required": .array([.string("prompt")]),
      ],
      isReadOnly: false
    )

    if tokenMode == .standard {
      readOnlyTools.removeAll { $0.name == "Outline" }
    }

    var result: [NativeToolDefinition]
    switch mode {
    case .plan:
      result = readOnlyTools + [bashTool]
    case .askBeforeChanges, .autonomous, .fullAccess:
      result = readOnlyTools + mutationTools + [bashTool]
    }
    if let allowedToolNames {
      result = result.filter { allowedToolNames.contains($0.name) }
    }
    if includeAgentTool {
      result.append(agentTool)
    }
    return result
  }

  /// ZCode 4.2.x parity tools that only touch in-memory plan state or read installed skills (all read-only).
  static func planTools(availableSkills: [String]) -> [NativeToolDefinition] {
    let skillList = availableSkills.isEmpty
      ? ""
      : " Available skills: \(availableSkills.joined(separator: ", "))."
    return [
      NativeToolDefinition(
        name: "TodoWrite",
        description: "Create and manage a structured task list for the current coding session. Use it for multi-step work: lay out the steps before starting, keep exactly one item `in_progress` while working on it, and mark items `completed` as you finish them. Each call replaces the whole list.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "todos": .object([
              "type": .string("array"),
              "items": .object([
                "type": .string("object"),
                "properties": .object([
                  "content": .object(["type": .string("string"), "description": .string("Brief description of the task")]),
                  "status": .object([
                    "type": .string("string"),
                    "enum": .array([.string("pending"), .string("in_progress"), .string("completed")]),
                    "description": .string("Current status of the task"),
                  ]),
                  "priority": .object([
                    "type": .string("string"),
                    "enum": .array([.string("high"), .string("medium"), .string("low")]),
                    "description": .string("Optional priority of the task"),
                  ]),
                  "activeForm": .object(["type": .string("string"), "description": .string("Optional present-tense title shown while the task is in progress")]),
                  "id": .object(["type": .string("string"), "description": .string("Optional stable id for the task")]),
                ]),
                "required": .array([.string("content"), .string("status")]),
              ]),
              "description": .string("The todo list to update (replaces the previous list)."),
            ]),
          ]),
          "required": .array([.string("todos")]),
        ],
        isReadOnly: true
      ),
      NativeToolDefinition(
        name: "TodoRead",
        description: "Return the current todo list for the session.",
        parametersSchema: ["type": .string("object"), "properties": .object([:]), "required": .array([])],
        isReadOnly: true
      ),
      NativeToolDefinition(
        name: "Skill",
        description: "Load a skill's instructions from the installed ZCode plugins (read-only) and follow them." + skillList,
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "skill": .object(["type": .string("string"), "description": .string("The name of a skill from the available-skills list. Do not guess names.")]),
            "args": .object(["type": .string("string"), "description": .string("Optional arguments for the skill")]),
          ]),
          "required": .array([.string("skill")]),
        ],
        isReadOnly: true
      ),
    ]
  }

  /// Classifies the risk level of a tool call for mode-based approval gating.
  public static func classifyRisk(
    request: ToolCallRequest,
    workspacePath: String
  ) -> ToolRiskLevel {
    let args = request.parsedArguments
    switch request.name {    case "Read", "Outline":
      let rawPath = Self.pathArgument(args)
      if !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if isProtectedVaultPath(rawPath, workspacePath: workspacePath) {
          return .blocked(reason: "Access to ZCode Mac encrypted vault files is always blocked.")
        }
        if (try? resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: false)) == nil {
          return .risky(reason: "Reads outside the active workspace (\(rawPath))")
        }
      }
      return .readOnly
    case "Glob":
      let rawSub = (args["path"] as? String) ?? ""
      let rawPattern = (args["pattern"] as? String) ?? ""
      if !rawSub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if isProtectedVaultPath(rawSub, workspacePath: workspacePath) {
          return .blocked(reason: "Access to ZCode Mac encrypted vault files is always blocked.")
        }
        if (try? resolvePath(rawSub, workspacePath: workspacePath, allowOutsideWorkspace: false)) == nil {
          return .risky(reason: "Searches outside the active workspace (\(rawSub))")
        }
      }
      let trimmedPattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmedPattern == "~" || trimmedPattern.hasPrefix("~/") || trimmedPattern.hasPrefix("/") {
        if isProtectedVaultPath(trimmedPattern, workspacePath: workspacePath) {
          return .blocked(reason: "Access to ZCode Mac encrypted vault files is always blocked.")
        }
        if (try? resolvePath(trimmedPattern, workspacePath: workspacePath, allowOutsideWorkspace: false)) == nil {
          return .risky(reason: "Searches outside the active workspace (\(trimmedPattern))")
        }
      }
      return .readOnly
    case "Grep":
      let rawSub = (args["path"] as? String) ?? ""
      if !rawSub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if isProtectedVaultPath(rawSub, workspacePath: workspacePath) {
          return .blocked(reason: "Access to ZCode Mac encrypted vault files is always blocked.")
        }
        if (try? resolvePath(rawSub, workspacePath: workspacePath, allowOutsideWorkspace: false)) == nil {
          return .risky(reason: "Searches outside the active workspace (\(rawSub))")
        }
      }
      return .readOnly
    case "Agent":
      let profile = NativeCapabilitiesStore.resolveSubagentProfile(named: args["subagent_type"] as? String)
      return profile.isReadOnly ? .readOnly : .workspaceMutation
    case "TodoWrite", "TodoRead", "Skill":
      return .readOnly
    case "Edit", "Write":
      let rawPath = Self.pathArgument(args)
      if isProtectedVaultPath(rawPath, workspacePath: workspacePath) {
        return .blocked(reason: "Access to ZCode Mac encrypted vault files is always blocked.")
      }
      if (try? resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: false)) == nil {
        return .risky(reason: "Modifies a file outside the active workspace (\(rawPath))")
      }
      return .workspaceMutation
    case "Bash":
      let cmd = ((args["command"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if let blocked = BashSafetyClassifier.destructiveReason(for: cmd) {
        return .blocked(reason: blocked)
      }
      if BashSafetyClassifier.isReadOnlyCommand(cmd) {
        return .readOnly
      }
      if let risky = BashSafetyClassifier.riskyReason(for: cmd) {
        return .risky(reason: risky)
      }
      return .workspaceMutation
    default:
      return .risky(reason: "Unknown tool '\(request.name)'")
    }
  }

  /// Determines whether a classified tool call requires interactive user confirmation in `mode`.
  public static func requiresApproval(
    risk: ToolRiskLevel,
    mode: AgentInteractionMode
  ) -> Bool {
    switch risk {
    case .readOnly, .blocked:
      return false
    case .workspaceMutation:
      return mode == .askBeforeChanges
    case .risky:
      return mode == .askBeforeChanges || mode == .autonomous
    }
  }

  /// Builds a concise user-facing approval request for a tool call that needs confirmation.
  public static func makeApprovalRequest(
    for request: ToolCallRequest,
    risk: ToolRiskLevel
  ) -> ToolApprovalRequest {
    let args = request.parsedArguments
    let summary: String
    let detail: String
    switch request.name {
    case "Edit", "Write":
      let path = (args["path"] as? String) ?? "(unknown path)"
      summary = path
      detail = request.name == "Write" ? "Create or overwrite \(path)" : "Edit \(path)"
    case "Bash":
      let cmd = ((args["command"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      summary = cmd.count > 96 ? String(cmd.prefix(96)) + "…" : cmd
      detail = cmd
    default:
      summary = request.name
      detail = request.argumentsJSON
    }
    let riskReason: String
    switch risk {
    case .risky(let reason): riskReason = reason
    case .workspaceMutation: riskReason = "Modifies workspace files or runs a shell command"
    case .blocked(let reason): riskReason = reason
    case .readOnly: riskReason = "Read-only inspection"
    }
    return ToolApprovalRequest(
      id: request.id,
      toolName: request.name,
      summary: summary,
      detail: detail,
      riskReason: riskReason
    )
  }

  /// Classifies a tool call for `ParallelToolScheduler` wave partitioning.
  public static func scheduledCall(
    for request: ToolCallRequest,
    workspacePath: String
  ) -> ScheduledToolCall {
    let args = request.parsedArguments
    switch request.name {
    case "Read", "Outline", "Glob", "Grep", "WebFetch":
      return ScheduledToolCall(id: request.id, toolName: request.name, isReadOnly: true)
    case "Agent":
      let profile = NativeCapabilitiesStore.resolveSubagentProfile(named: args["subagent_type"] as? String)
      return ScheduledToolCall(id: request.id, toolName: request.name, isReadOnly: profile.isReadOnly)
    case "Edit", "Write":
      let rawPath = (args["path"] as? String) ?? ""
      let resolved = (try? resolveWorkspacePath(rawPath, workspacePath: workspacePath))?.path
      return ScheduledToolCall(
        id: request.id,
        toolName: request.name,
        isReadOnly: false,
        mutationResourceKey: resolved
      )
    case "Bash":
      let cmd = (args["command"] as? String) ?? ""
      let readOnly = BashSafetyClassifier.isReadOnlyCommand(cmd)
      return ScheduledToolCall(id: request.id, toolName: request.name, isReadOnly: readOnly)
    default:
      return ScheduledToolCall(id: request.id, toolName: request.name, isReadOnly: false)
    }
  }

  /// Executes a single tool call inside `workspacePath` respecting `interactionMode` and `tokenMode`.
  public static func execute(
    request: ToolCallRequest,
    workspacePath: String,
    interactionMode: AgentInteractionMode,
    tokenMode: TokenOptimizationMode,
    allowApprovedExternalPaths: Bool = false,
    readFileStateTracker: NativeReadFileStateTracker? = nil,
    todoTracker: NativeTodoTracker? = nil
  ) async -> NativeToolExecutionResult {
    let started = Date()
    let args = request.parsedArguments
    let allowOutside = allowApprovedExternalPaths || interactionMode == .fullAccess

    switch request.name {
    case "TodoWrite", "TodoRead", "Skill":
      return NativePlanTools.execute(request: request, todoTracker: todoTracker, workspacePath: workspacePath, started: started)
    case "Read":
      return runRead(
        args: args,
        workspacePath: workspacePath,
        tokenMode: tokenMode,
        allowOutside: allowOutside,
        readFileStateTracker: readFileStateTracker,
        started: started
      )
    case "Outline":
      return runOutline(args: args, workspacePath: workspacePath, allowOutside: allowOutside, started: started)
    case "Glob":
      return runGlob(args: args, workspacePath: workspacePath, tokenMode: tokenMode, allowOutside: allowOutside, started: started)
    case "Grep":
      return runGrep(args: args, workspacePath: workspacePath, tokenMode: tokenMode, allowOutside: allowOutside, started: started)
    case "WebFetch":
      let urlStr = (args["url"] as? String) ?? ""
      let timeout = min(60, max(5, (args["timeout_seconds"] as? Int) ?? 25))
      return await NativeWebFetch.fetch(
        urlString: urlStr,
        workspacePath: workspacePath,
        tokenMode: tokenMode,
        timeoutSeconds: TimeInterval(timeout),
        started: started
      )
    case "Edit":
      guard interactionMode.allowsFileMutations else {
        let editPath = (args["path"] as? String) ?? (args["file_path"] as? String) ?? ""
        return errorResult(tool: "Edit", summary: editPath, message: "Edit is disabled in \(interactionMode.displayName). Switch to Autonomous, Ask before changes, or Full access to modify files.", started: started)
      }
      return runEdit(
        args: args,
        workspacePath: workspacePath,
        allowOutside: allowOutside,
        readFileStateTracker: readFileStateTracker,
        started: started
      )
    case "Write":
      guard interactionMode.allowsFileMutations else {
        let writePath = (args["path"] as? String) ?? (args["file_path"] as? String) ?? ""
        return errorResult(tool: "Write", summary: writePath, message: "Write is disabled in \(interactionMode.displayName). Switch to Autonomous, Ask before changes, or Full access to create/overwrite files.", started: started)
      }
      return runWrite(
        args: args,
        workspacePath: workspacePath,
        allowOutside: allowOutside,
        readFileStateTracker: readFileStateTracker,
        started: started
      )
    case "Bash":
      let command = ((args["command"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !command.isEmpty else {
        return errorResult(tool: "Bash", summary: "", message: "Missing required parameter: command", started: started)
      }
      if interactionMode == .plan && !BashSafetyClassifier.isReadOnlyCommand(command) {
        return errorResult(tool: "Bash", summary: command, message: "Only strictly read-only Bash commands are allowed in Plan mode.", started: started)
      }
      if let danger = BashSafetyClassifier.destructiveReason(for: command) {
        return errorResult(tool: "Bash", summary: command, message: "Blocked by safety guard: \(danger)", started: started)
      }
      let timeout = min(120, max(5, (args["timeout_seconds"] as? Int) ?? 45))
      let record = await NativeShellRunner.run(
        command: command,
        workspacePath: workspacePath,
        tokenMode: tokenMode,
        timeoutSeconds: TimeInterval(timeout)
      )
      return NativeToolExecutionResult(record: record, isError: (record.exitCode ?? 0) != 0)
    default:
      return errorResult(tool: request.name, summary: request.name, message: "Unknown tool '\(request.name)'.", started: started)
    }
  }

  // MARK: - Workspace Path Safety

  public static func isProtectedVaultPath(_ rawPath: String, workspacePath: String) -> Bool {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let expanded = (trimmed == "~" || trimmed.hasPrefix("~/"))
      ? (trimmed as NSString).expandingTildeInPath
      : trimmed
    let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    let candidate = expanded.hasPrefix("/")
      ? URL(fileURLWithPath: expanded).standardizedFileURL
      : rootURL.appendingPathComponent(expanded).standardizedFileURL
    let resolved = FileManager.default.fileExists(atPath: candidate.path)
      ? candidate.resolvingSymlinksInPath().path
      : candidate.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(candidate.lastPathComponent).path
    return resolved.hasSuffix("/.zcode/native/vault.key") || resolved.hasSuffix("/.zcode/native/vault.enc")
  }

  public static func resolveWorkspacePath(_ rawPath: String, workspacePath: String) throws -> URL {
    try resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: false)
  }

  public static func resolvePath(
    _ rawPath: String,
    workspacePath: String,
    allowOutsideWorkspace: Bool
  ) throws -> URL {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      throw NSError(domain: "NativeWorkspaceTools", code: 1, userInfo: [NSLocalizedDescriptionKey: "Path cannot be empty."])
    }
    let expanded = (trimmed == "~" || trimmed.hasPrefix("~/"))
      ? (trimmed as NSString).expandingTildeInPath
      : trimmed
    let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    let candidate: URL
    if expanded.hasPrefix("/") {
      candidate = URL(fileURLWithPath: expanded).standardizedFileURL
    } else {
      candidate = rootURL.appendingPathComponent(expanded).standardizedFileURL
    }
    let resolved = FileManager.default.fileExists(atPath: candidate.path)
      ? candidate.resolvingSymlinksInPath()
      : candidate.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(candidate.lastPathComponent)

    if resolved.path.hasSuffix("/.zcode/native/vault.key") || resolved.path.hasSuffix("/.zcode/native/vault.enc") {
      throw NSError(
        domain: "NativeWorkspaceTools",
        code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Access to ZCode Mac encrypted vault files is always blocked."]
      )
    }

    if !allowOutsideWorkspace {
      let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
      guard resolved.path == rootURL.path || resolved.path.hasPrefix(rootPrefix) else {
        throw NSError(
          domain: "NativeWorkspaceTools",
          code: 2,
          userInfo: [NSLocalizedDescriptionKey: "Path '\(rawPath)' resolves outside the active workspace (\(rootURL.path))."]
        )
      }
    }
    return resolved
  }

  // MARK: - Individual Tool Handlers

  private static func runRead(
    args: [String: Any],
    workspacePath: String,
    tokenMode: TokenOptimizationMode,
    allowOutside: Bool,
    readFileStateTracker: NativeReadFileStateTracker? = nil,
    started: Date
  ) -> NativeToolExecutionResult {
    let rawPath = (args["file_path"] as? String) ?? (args["path"] as? String) ?? ""
    do {
      let url = try resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)

      if NativePDFExtractor.isPDF(url: url) {
        let startPage = max(1, (args["offset"] as? Int) ?? 1)
        let defaultMaxPages = tokenMode == .saver ? 12 : 25
        let maxPages = min(100, max(1, (args["limit"] as? Int) ?? defaultMaxPages))
        let byteCap = tokenMode == .saver ? 12_000 : maxReadBytes
        let extracted = try NativePDFExtractor.extractText(
          from: url,
          startPage: startPage,
          maxPages: maxPages,
          maxBytes: byteCap
        )
        let ocrTag = extracted.ocrPagesCount > 0 ? " +\(extracted.ocrPagesCount) OCR" : ""
        let summary = "\(rawPath) (pdf p.\(extracted.startPage)-\(extracted.endPage)/\(extracted.pageCount)\(ocrTag))"
        return okResult(tool: "Read", summary: summary, raw: extracted.text, started: started)
      }

      if NativeImageOCR.isImage(url: url) {
        let byteCap = tokenMode == .saver ? 12_000 : maxReadBytes
        let extracted = try NativeImageOCR.extractText(from: url, maxBytes: byteCap)
        return okResult(tool: "Read", summary: "\(rawPath) (image OCR)", raw: extracted.text, started: started)
      }

      let content = try String(contentsOf: url, encoding: .utf8)
      readFileStateTracker?.recordRead(url: url, content: content)
      let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
      let hasExplicitOffset = args["offset"] != nil
      let hasExplicitLimit = args["limit"] != nil

      // Token Saver outline-assisted compaction: when reading a large file (>120 lines) without
      // an explicit line slice, return the structural outline + first 50 lines (60-85% fewer tokens).
      if tokenMode == .saver && !hasExplicitOffset && !hasExplicitLimit && lines.count > 120 {
        let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL
        var sections: [String] = []
        sections.append("File: \(rawPath) (\(lines.count) lines) [Token Saver: outline + preview — call Read(path, offset, limit) for exact slices]")
        var hasOutline = false
        if let outline = try? StructuralOutliner.outlineFile(at: url, workspaceRoot: rootURL), !outline.entries.isEmpty {
          sections.append(outline.renderedText)
          hasOutline = true
        }
        let previewCount = min(hasOutline ? 20 : 50, lines.count)
        let previewLines = (0..<previewCount).map { idx in
          String(format: "%4d | %@", idx + 1, String(lines[idx]))
        }
        sections.append("--- Preview (lines 1-\(previewCount) of \(lines.count)) ---\n" + previewLines.joined(separator: "\n"))
        let compacted = sections.joined(separator: "\n\n")
        let rawSample = content.utf8.count > 128_000 ? String(content.prefix(128_000)) : content
        let duration = Int(Date().timeIntervalSince(started) * 1000)
        let record = ToolCallRecord(
          toolName: "Read",
          summary: "\(rawPath) (outline+preview)",
          rawOutput: rawSample,
          compactedOutput: compacted,
          exitCode: 0,
          durationMs: duration
        )
        return NativeToolExecutionResult(record: record, isError: false)
      }

      let offset = max(1, (args["offset"] as? Int) ?? 1)
      let defaultLimit = tokenMode == .saver ? 120 : 200
      let byteCap = tokenMode == .saver ? 12_000 : maxReadBytes
      let limit = min(800, max(1, (args["limit"] as? Int) ?? defaultLimit))
      guard offset <= max(1, lines.count) else {
        return okResult(tool: "Read", summary: rawPath, raw: "(file has \(lines.count) lines; offset \(offset) is past EOF)", started: started)
      }
      let endIdx = min(lines.count, offset - 1 + limit)
      var renderedLines: [String] = []
      var totalBytes = 0
      var truncated = false
      for idx in (offset - 1)..<endIdx {
        let formatted = String(format: "%4d | %@", idx + 1, String(lines[idx]))
        totalBytes += formatted.utf8.count + 1
        if totalBytes > byteCap {
          truncated = true
          break
        }
        renderedLines.append(formatted)
      }
      var header = "File: \(rawPath) (lines \(offset)-\(offset + renderedLines.count - 1) of \(lines.count))"
      if endIdx < lines.count || truncated {
        header += " — use offset/limit or Outline for more"
      }
      let output = ([header] + renderedLines).joined(separator: "\n")
      return okResult(tool: "Read", summary: "\(rawPath):\(offset)", raw: output, started: started)
    } catch {
      return errorResult(tool: "Read", summary: rawPath, message: error.localizedDescription, started: started)
    }
  }

  private static func runOutline(args: [String: Any], workspacePath: String, allowOutside: Bool, started: Date) -> NativeToolExecutionResult {
    let rawPath = (args["path"] as? String) ?? ""
    do {
      let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL
      let fileURL = try resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)
      let result = try StructuralOutliner.outlineFile(at: fileURL, workspaceRoot: rootURL)
      let rawText = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? result.renderedText
      let duration = Int(Date().timeIntervalSince(started) * 1000)
      let record = ToolCallRecord(
        toolName: "Outline",
        summary: result.relativePath,
        rawOutput: rawText,
        compactedOutput: result.renderedText,
        exitCode: 0,
        durationMs: duration
      )
      return NativeToolExecutionResult(record: record, isError: false)
    } catch {
      return errorResult(tool: "Outline", summary: rawPath, message: error.localizedDescription, started: started)
    }
  }

  private static func runGlob(
    args: [String: Any],
    workspacePath: String,
    tokenMode: TokenOptimizationMode,
    allowOutside: Bool,
    started: Date
  ) -> NativeToolExecutionResult {
    let pattern = ((args["pattern"] as? String) ?? "*").trimmingCharacters(in: .whitespacesAndNewlines)
    let subPath = args["path"] as? String
    let offset = max(0, (args["offset"] as? Int) ?? 0)
    let limit = min(500, max(1, (args["limit"] as? Int) ?? 100))

    do {
      let searchRoot: URL
      if let subPath, !subPath.isEmpty {
        searchRoot = try resolvePath(subPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)
      } else {
        searchRoot = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
      }
      let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
      let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

      var effectivePattern = pattern
      if effectivePattern == "~" || effectivePattern.hasPrefix("~/") {
        let expandedPattern = (effectivePattern as NSString).expandingTildeInPath
        let stdExpanded = URL(fileURLWithPath: expandedPattern).standardizedFileURL.path
        if stdExpanded.hasPrefix(rootPrefix) {
          effectivePattern = String(stdExpanded.dropFirst(rootPrefix.count))
        } else if stdExpanded == rootURL.path {
          effectivePattern = "**/*"
        } else if !allowOutside {
          return errorResult(
            tool: "Glob",
            summary: pattern,
            message: "Pattern '\(pattern)' resolves outside the active workspace (\(rootURL.path)).",
            started: started
          )
        } else {
          effectivePattern = stdExpanded
        }
      }
      if effectivePattern.isEmpty {
        effectivePattern = "**/*"
      }
      let regex = try globToRegex(effectivePattern)

      var matches: [String] = []
      let fm = FileManager.default
      if let enumerator = fm.enumerator(
        at: searchRoot,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: []
      ) {
        for case let url as URL in enumerator {
          let name = url.lastPathComponent
          let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
          if isDir {
            if skippedDirectories.contains(name) { enumerator.skipDescendants() }
            continue
          }
          let std = url.standardizedFileURL.path
          let rel = std.hasPrefix(rootPrefix) ? String(std.dropFirst(rootPrefix.count)) : name
          let range = NSRange(location: 0, length: rel.utf16.count)
          if regex.firstMatch(in: rel, options: [], range: range) != nil
            || (!effectivePattern.contains("/") && regex.firstMatch(in: name, options: [], range: NSRange(location: 0, length: name.utf16.count)) != nil)
          {
            matches.append(rel)
          }
        }
      }

      matches.sort()
      let totalMatches = matches.count
      let page = Array(matches.dropFirst(offset).prefix(limit))
      let (raw, compacted) = OutputCompactor.compactGlobOutput(
        matches: page,
        limit: limit,
        pattern: pattern,
        mode: tokenMode,
        offset: offset,
        totalMatches: totalMatches
      )
      let duration = Int(Date().timeIntervalSince(started) * 1000)
      return NativeToolExecutionResult(
        record: ToolCallRecord(
          toolName: "Glob",
          summary: pattern,
          rawOutput: raw,
          compactedOutput: compacted,
          exitCode: 0,
          durationMs: duration
        ),
        isError: false
      )
    } catch {
      return errorResult(tool: "Glob", summary: pattern, message: error.localizedDescription, started: started)
    }
  }

  private static func runGrep(
    args: [String: Any],
    workspacePath: String,
    tokenMode: TokenOptimizationMode,
    allowOutside: Bool,
    started: Date
  ) -> NativeToolExecutionResult {
    let pattern = (args["pattern"] as? String) ?? ""
    guard !pattern.isEmpty else {
      return errorResult(tool: "Grep", summary: "", message: "Missing required parameter: pattern", started: started)
    }
    let subPath = args["path"] as? String
    let globFilter = args["glob"] as? String
    let caseInsensitive = (args["case_insensitive"] as? Bool) ?? false
    let offset = max(0, (args["offset"] as? Int) ?? 0)
    let limit = min(200, max(1, (args["limit"] as? Int) ?? 60))

    do {
      let searchTarget: URL
      if let subPath, !subPath.isEmpty {
        searchTarget = try resolvePath(subPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)
      } else {
        searchTarget = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
      }

      // Fast path: native ripgrep (`rg`) or `git grep` for < 15 ms repository-wide search.
      if let fastResult = runFastSubprocessGrep(
        pattern: pattern,
        workspacePath: workspacePath,
        searchTarget: searchTarget,
        subPath: subPath,
        globFilter: globFilter,
        caseInsensitive: caseInsensitive,
        offset: offset,
        limit: limit
      ) {
        let (raw, compacted) = OutputCompactor.compactGrepOutput(
          hits: fastResult.hits,
          limit: limit,
          pattern: pattern,
          mode: tokenMode,
          offset: offset,
          totalMatches: fastResult.totalMatches
        )
        let duration = Int(Date().timeIntervalSince(started) * 1000)
        return NativeToolExecutionResult(
          record: ToolCallRecord(
            toolName: "Grep",
            summary: pattern,
            rawOutput: raw,
            compactedOutput: compacted,
            exitCode: 0,
            durationMs: duration
          ),
          isError: false
        )
      }

      let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
      let regex: NSRegularExpression
      if let compiled = try? NSRegularExpression(pattern: pattern, options: options) {
        regex = compiled
      } else {
        regex = try NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: pattern), options: options)
      }
      let fileRegex = try globFilter.flatMap { $0.isEmpty ? nil : try globToRegex($0) }

      let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
      let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

      var hits: [String] = []
      var totalMatches = 0
      let fm = FileManager.default
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: searchTarget.path, isDirectory: &isDir) else {
        return errorResult(tool: "Grep", summary: pattern, message: "Target path does not exist.", started: started)
      }

      let targetedSkipped = explicitlyTargetedSkippedDirs(subPath: subPath)
      let effectiveSkipped = skippedDirectories.subtracting(targetedSkipped)

      func scanFile(_ fileURL: URL) {
        let stdPath = fileURL.standardizedFileURL.path
        if stdPath.hasSuffix("/.zcode/native/vault.key") || stdPath.hasSuffix("/.zcode/native/vault.enc") { return }
        let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 && size <= maxSearchFileBytes else { return }
        guard let data = try? Data(contentsOf: fileURL),
          !data.prefix(512).contains(0), // skip binary files
          let content = String(data: data, encoding: .utf8)
        else { return }

        let std = fileURL.standardizedFileURL.path
        let rel = std.hasPrefix(rootPrefix) ? String(std.dropFirst(rootPrefix.count)) : fileURL.lastPathComponent
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, lineSub) in lines.enumerated() {
          let line = String(lineSub)
          let nsRange = NSRange(location: 0, length: line.utf16.count)
          if regex.firstMatch(in: line, options: [], range: nsRange) != nil {
            if totalMatches >= offset && hits.count < limit {
              let trimmedLine = line.count > 220 ? String(line.prefix(220)) + "…" : line
              hits.append("\(rel):\(idx + 1): \(trimmedLine)")
            }
            totalMatches += 1
          }
        }
      }

      if !isDir.boolValue {
        scanFile(searchTarget)
      } else if let enumerator = fm.enumerator(at: searchTarget, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
        for case let url as URL in enumerator {
          let name = url.lastPathComponent
          let entryIsDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
          if entryIsDir {
            if effectiveSkipped.contains(name) { enumerator.skipDescendants() }
            continue
          }
          if let fileRegex {
            let std = url.standardizedFileURL.path
            let rel = std.hasPrefix(rootPrefix) ? String(std.dropFirst(rootPrefix.count)) : name
            let matchRel = fileRegex.firstMatch(in: rel, options: [], range: NSRange(location: 0, length: rel.utf16.count)) != nil
            let matchName = fileRegex.firstMatch(in: name, options: [], range: NSRange(location: 0, length: name.utf16.count)) != nil
            if !matchRel && !matchName { continue }
          }
          scanFile(url)
        }
      }

      let (raw, compacted) = OutputCompactor.compactGrepOutput(
        hits: hits,
        limit: limit,
        pattern: pattern,
        mode: tokenMode,
        offset: offset,
        totalMatches: totalMatches
      )
      let duration = Int(Date().timeIntervalSince(started) * 1000)
      return NativeToolExecutionResult(
        record: ToolCallRecord(
          toolName: "Grep",
          summary: pattern,
          rawOutput: raw,
          compactedOutput: compacted,
          exitCode: 0,
          durationMs: duration
        ),
        isError: false
      )
    } catch {
      return errorResult(tool: "Grep", summary: pattern, message: error.localizedDescription, started: started)
    }
  }

  /// Attempts native `rg` (ripgrep) or `git grep` for < 15 ms repository search.
  /// Returns `nil` if neither tool is applicable or if the subprocess errors, allowing pure-Swift fallback.
  private static func runFastSubprocessGrep(
    pattern: String,
    workspacePath: String,
    searchTarget: URL,
    subPath: String?,
    globFilter: String?,
    caseInsensitive: Bool,
    offset: Int,
    limit: Int
  ) -> (hits: [String], totalMatches: Int)? {
    let fm = FileManager.default
    guard fm.fileExists(atPath: searchTarget.path) else { return nil }

    let rgCandidates = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"]
    let executable: String
    var args: [String] = []

    let targetedSkipped = explicitlyTargetedSkippedDirs(subPath: subPath)
    let targetsHidden = targetsHiddenPath(subPath: subPath)
    let effectiveSkipped = skippedDirectories.subtracting(targetedSkipped)

    if let rgPath = rgCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
      executable = rgPath
      args = [
        "--no-heading",
        "--line-number",
        "--with-filename",
        "--color", "never",
        "--max-filesize", "1M",
      ]
      if targetsHidden || !targetedSkipped.isEmpty {
        args.append(contentsOf: ["--hidden", "--no-ignore"])
      }
      if caseInsensitive { args.append("-i") }
      if let globFilter, !globFilter.isEmpty {
        args.append(contentsOf: ["-g", globFilter])
      }
      for dir in effectiveSkipped.sorted() {
        args.append(contentsOf: ["-g", "!\(dir)"])
      }
      args.append(contentsOf: ["-g", "!.zcode/native/vault.key", "-g", "!.zcode/native/vault.enc"])
      args.append(contentsOf: ["--", pattern])
      if let subPath, !subPath.isEmpty {
        args.append(subPath)
      } else {
        args.append(".")
      }
    } else if fm.fileExists(atPath: "\(workspacePath)/.git") && fm.isExecutableFile(atPath: "/usr/bin/git") {
      // Only use git grep for tracked paths; fall back to pure Swift for hidden/skipped explicit paths
      // (e.g., `.zcode/scratch`) which are untracked or gitignored.
      if targetsHidden || !targetedSkipped.isEmpty {
        return nil
      }
      if let subPath, !subPath.isEmpty, let globFilter, !globFilter.isEmpty {
        return nil
      }
      executable = "/usr/bin/git"
      args = ["-C", workspacePath, "grep", "-n", "-I", "--no-color", "-E"]
      if caseInsensitive { args.append("-i") }
      args.append(contentsOf: ["-e", pattern])
      if let subPath, !subPath.isEmpty {
        args.append(contentsOf: ["--", subPath])
      } else if let globFilter, !globFilter.isEmpty {
        let pathspec = globFilter.contains("/") ? ":(glob)\(globFilter)" : ":(glob)**/\(globFilter)"
        args.append(contentsOf: ["--", pathspec])
      }
    } else {
      return nil
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: workspacePath)
    let outPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = Pipe()

    do {
      try process.run()
    } catch {
      return nil
    }

    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    // Exit code 0 = matches found, 1 = no matches found, >= 2 = regex/usage error (fall back to Swift)
    guard process.terminationStatus == 0 || process.terminationStatus == 1 else {
      return nil
    }
    if process.terminationStatus == 1 || data.isEmpty {
      return (hits: [], totalMatches: 0)
    }
    guard let text = String(data: data, encoding: .utf8) else { return nil }

    let allLines = text.split(separator: "\n", omittingEmptySubsequences: true)
    let totalMatches = allLines.count
    var hits: [String] = []
    hits.reserveCapacity(min(limit, 64))
    for rawLine in allLines.dropFirst(offset) {
      if hits.count >= limit { break }
      var line = String(rawLine)
      if line.hasPrefix("./") {
        line = String(line.dropFirst(2))
      }
      // Normalize `file:line:content` to `file:line: content` and cap line length
      if let firstColon = line.firstIndex(of: ":") {
        let afterFirst = line.index(after: firstColon)
        if let secondColon = line[afterFirst...].firstIndex(of: ":") {
          let prefix = String(line[...secondColon])
          let body = String(line[line.index(after: secondColon)...])
          let trimmedBody = body.count > 220 ? String(body.prefix(220)) + "…" : body
          hits.append("\(prefix) \(trimmedBody)")
        } else {
          hits.append(line.count > 240 ? String(line.prefix(240)) + "…" : line)
        }
      } else {
        hits.append(line.count > 240 ? String(line.prefix(240)) + "…" : line)
      }
    }
    return (hits: hits, totalMatches: totalMatches)
  }

  /// File-path argument for the tools advertised with `file_path` (ZCode 4.2.x) that still accept `path`.
  static func pathArgument(_ args: [String: Any]) -> String {
    (args["file_path"] as? String) ?? (args["path"] as? String) ?? ""
  }

  /// ZCode 4.2.x coerces `replace_all` from booleans, numbers (`1`/`0`), and the strings
  /// `true`/`1`/`yes`/`y`/`on` (+ negatives); a string must not silently become `false`.
  static func coerceBool(_ value: Any?) -> Bool? {
    switch value {
    case let bool as Bool:
      return bool
    case let number as NSNumber:
      return number.doubleValue == 1 ? true : (number.doubleValue == 0 ? false : nil)
    case let string as String:
      switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
      case "true", "1", "yes", "y", "on": return true
      case "false", "0", "no", "n", "off": return false
      default: return nil
      }
    default:
      return nil
    }
  }

  private static func runEdit(
    args: [String: Any],
    workspacePath: String,
    allowOutside: Bool,
    readFileStateTracker: NativeReadFileStateTracker? = nil,
    started: Date
  ) -> NativeToolExecutionResult {
    let rawPath = (args["file_path"] as? String) ?? (args["path"] as? String) ?? ""
    guard let oldStr = (args["old_string"] as? String) ?? (args["oldString"] as? String), !oldStr.isEmpty,
      let newStr = (args["new_string"] as? String) ?? (args["newString"] as? String)
    else {
      return errorResult(tool: "Edit", summary: rawPath, message: "Missing required parameters: old_string and new_string.", started: started)
    }
    let replaceAll = Self.coerceBool(args["replace_all"]) ?? Self.coerceBool(args["replaceAll"]) ?? false

    do {
      let url = try resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)
      let content = try NativeEditMatcher.decodeEditableUTF8(at: url, rawPath: rawPath)

      if let tracker = readFileStateTracker {
        switch tracker.validateBeforeEdit(url: url, currentContent: content) {
        case .ok:
          break
        case .notRead:
          return errorResult(
            tool: "Edit",
            summary: rawPath,
            message: "File has not been read yet. Read it first before writing to it.",
            started: started
          )
        case .stale:
          return errorResult(
            tool: "Edit",
            summary: rawPath,
            message: "File has been modified since read, either by the user or by an external tool. Read it again before attempting to write it.",
            started: started
          )
        }
      }

      let match = try NativeEditMatcher.applyEdit(
        content: content,
        oldString: oldStr,
        newString: newStr,
        replaceAll: replaceAll,
        filePath: rawPath
      )
      try match.updatedContent.write(to: url, atomically: true, encoding: .utf8)
      readFileStateTracker?.recordWrite(url: url, content: match.updatedContent)

      let sign = match.lineDelta >= 0 ? "+\(match.lineDelta)" : "\(match.lineDelta)"
      let countLabel = match.replacementCount == 1 ? "1 replacement" : "\(match.replacementCount) replacements"
      let strategyNote = match.strategy == .exact ? "" : " via \(match.strategy.rawValue)"
      let header = "Updated \(rawPath) (\(countLabel), \(sign) lines\(strategyNote)).\(NativeEditMatcher.freshnessSuffix)"
      let output = match.structuredDiff.isEmpty ? header : "\(header)\n\n\(match.structuredDiff)"
      return okResult(
        tool: "Edit",
        summary: rawPath,
        raw: output,
        started: started
      )
    } catch {
      return errorResult(tool: "Edit", summary: rawPath, message: error.localizedDescription, started: started)
    }
  }

  private static func runWrite(
    args: [String: Any],
    workspacePath: String,
    allowOutside: Bool,
    readFileStateTracker: NativeReadFileStateTracker? = nil,
    started: Date
  ) -> NativeToolExecutionResult {
    let rawPath = (args["file_path"] as? String) ?? (args["path"] as? String) ?? ""
    guard let content = args["content"] as? String else {
      return errorResult(tool: "Write", summary: rawPath, message: "Missing required parameter: content.", started: started)
    }
    do {
      let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
      let rootURL = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()

      // Guard against accidental nested duplicate workspace folder (e.g., Write("my-repo/file.md")
      // when workspacePath is already ".../my-repo" and ".../my-repo/my-repo" does not exist).
      if !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~") {
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let workspaceBasename = rootURL.lastPathComponent
        if components.count >= 2, components[0] == workspaceBasename {
          let nestedDir = rootURL.appendingPathComponent(workspaceBasename, isDirectory: true)
          var nestedIsDir: ObjCBool = false
          if !(FileManager.default.fileExists(atPath: nestedDir.path, isDirectory: &nestedIsDir) && nestedIsDir.boolValue) {
            let suggested = components.dropFirst().joined(separator: "/")
            return errorResult(
              tool: "Write",
              summary: rawPath,
              message: "Path '\(rawPath)' duplicates the workspace root folder name '\(workspaceBasename)/', which would create a nested '\(workspaceBasename)/\(workspaceBasename)/' directory. Use '\(suggested)' to write at the workspace root, or create '\(workspaceBasename)/' explicitly first if a nested directory is intended.",
              started: started
            )
          }
        }
      }

      let url = try resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try content.write(to: url, atomically: true, encoding: .utf8)
      readFileStateTracker?.recordWrite(url: url, content: content)

      let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
      let resolvedPath = url.standardizedFileURL.path
      let displayPath = resolvedPath.hasPrefix(rootPrefix)
        ? String(resolvedPath.dropFirst(rootPrefix.count))
        : resolvedPath
      let lineCount = content.split(separator: "\n", omittingEmptySubsequences: false).count
      var response = "Wrote \(displayPath) (\(ByteFormatter.format(content.utf8.count)), \(lineCount) lines)."
      if content.utf8.count >= 200 {
        let findings = GenerationIntegrityChecker.inspect(content)
        if let advisory = GenerationIntegrityChecker.advisoryBanner(for: findings) {
          response += "\n\n\(advisory)"
        }
      }
      return okResult(
        tool: "Write",
        summary: displayPath,
        raw: response,
        started: started
      )
    } catch {
      return errorResult(tool: "Write", summary: rawPath, message: error.localizedDescription, started: started)
    }
  }

  private static func explicitlyTargetedSkippedDirs(subPath: String?) -> Set<String> {
    guard let subPath, !subPath.isEmpty else { return [] }
    let components = subPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    var targeted: Set<String> = []
    for component in components where skippedDirectories.contains(component) {
      targeted.insert(component)
    }
    return targeted
  }

  private static func targetsHiddenPath(subPath: String?) -> Bool {
    guard let subPath, !subPath.isEmpty else { return false }
    let components = subPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    return components.contains { $0.hasPrefix(".") && $0 != "." && $0 != ".." }
  }

  // MARK: - Helpers

  private static func okResult(tool: String, summary: String, raw: String, started: Date) -> NativeToolExecutionResult {
    let duration = Int(Date().timeIntervalSince(started) * 1000)
    return NativeToolExecutionResult(
      record: ToolCallRecord(
        toolName: tool,
        summary: summary,
        rawOutput: raw,
        compactedOutput: raw,
        exitCode: 0,
        durationMs: duration
      ),
      isError: false
    )
  }

  private static func errorResult(tool: String, summary: String, message: String, started: Date) -> NativeToolExecutionResult {
    let duration = Int(Date().timeIntervalSince(started) * 1000)
    let text = "Error: \(message)"
    return NativeToolExecutionResult(
      record: ToolCallRecord(
        toolName: tool,
        summary: summary,
        rawOutput: text,
        compactedOutput: text,
        exitCode: 1,
        durationMs: duration
      ),
      isError: true
    )
  }

  public static func globToRegex(_ pattern: String) throws -> NSRegularExpression {
    var regex = "^"
    let chars = Array(pattern)
    var i = 0
    while i < chars.count {
      let c = chars[i]
      if c == "*" {
        if i + 1 < chars.count && chars[i + 1] == "*" {
          if i + 2 < chars.count && chars[i + 2] == "/" {
            regex += "(?:.*/)?"
            i += 3
            continue
          } else {
            regex += ".*"
            i += 2
            continue
          }
        } else {
          regex += "[^/]*"
        }
      } else if c == "?" {
        regex += "[^/]"
      } else if c == "{" {
        if let close = chars[i...].firstIndex(of: "}") {
          let inner = String(chars[(i + 1)..<close])
          let alts = inner.split(separator: ",").map { NSRegularExpression.escapedPattern(for: String($0)) }
          regex += "(?:" + alts.joined(separator: "|") + ")"
          i = close + 1
          continue
        } else {
          regex += "\\{"
        }
      } else {
        regex += NSRegularExpression.escapedPattern(for: String(c))
      }
      i += 1
    }
    regex += "$"
    return try NSRegularExpression(pattern: regex, options: [])
  }
}
