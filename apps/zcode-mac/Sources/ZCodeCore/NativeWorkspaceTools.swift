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
    ".git", "node_modules", ".build", ".swiftpm", "dist", "build", "out",
    ".next", "target", "__pycache__", ".venv", ".e2e-cache", ".e2e-artifacts",
  ]

  /// Returns tool definitions permitted for the active interaction mode.
  public static func definitions(
    for mode: AgentInteractionMode,
    includeAgentTool: Bool = false,
    allowedToolNames: Set<String>? = nil
  ) -> [NativeToolDefinition] {
    let readOnlyTools: [NativeToolDefinition] = [
      NativeToolDefinition(
        name: "Read",
        description: "Read a file in the workspace. For text files, returns 1-based line numbers (use offset/limit as line range; prefer Outline first for large source files). For `.pdf` files, extracts embedded text via PDFKit with automatic on-device Vision OCR fallback for scanned pages (use offset as 1-based start page and limit as max pages). For image files (`.png`, `.jpg`, `.heic`, `.tiff`, `.webp`, `.bmp`, `.gif`), runs on-device Apple Vision OCR.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "path": .object(["type": .string("string"), "description": .string("Relative path inside the workspace (or absolute path inside workspace).")]),
            "offset": .object(["type": .string("integer"), "description": .string("1-based starting line number (default 1).")]),
            "limit": .object(["type": .string("integer"), "description": .string("Maximum number of lines to return (default 200, max 800).")]),
          ]),
          "required": .array([.string("path")]),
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
            "limit": .object(["type": .string("integer"), "description": .string("Max results to return (default 100).")]),
          ]),
          "required": .array([.string("pattern")]),
        ],
        isReadOnly: true
      ),
      NativeToolDefinition(
        name: "Grep",
        description: "Search file contents in the workspace using a regular expression or literal string. Returns matching file:line:text entries.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "pattern": .object(["type": .string("string"), "description": .string("Regex or literal text pattern to search for.")]),
            "path": .object(["type": .string("string"), "description": .string("Optional relative file or subdirectory to search.")]),
            "glob": .object(["type": .string("string"), "description": .string("Optional file glob filter (e.g. '*.swift', '*.md').")]),
            "case_insensitive": .object(["type": .string("boolean"), "description": .string("Case-insensitive match (default false).")]),
            "limit": .object(["type": .string("integer"), "description": .string("Maximum matches to return (default 60).")]),
          ]),
          "required": .array([.string("pattern")]),
        ],
        isReadOnly: true
      ),
    ]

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
            "path": .object(["type": .string("string"), "description": .string("Relative path inside the workspace.")]),
            "old_string": .object(["type": .string("string"), "description": .string("Exact existing text to replace.")]),
            "new_string": .object(["type": .string("string"), "description": .string("Replacement text.")]),
            "replace_all": .object(["type": .string("boolean"), "description": .string("Replace every occurrence instead of requiring a unique match (default false).")]),
          ]),
          "required": .array([.string("path"), .string("old_string"), .string("new_string")]),
        ],
        isReadOnly: false
      ),
      NativeToolDefinition(
        name: "Write",
        description: "Create or overwrite a text file inside the workspace (creates parent directories automatically).",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "path": .object(["type": .string("string"), "description": .string("Relative path inside the workspace.")]),
            "content": .object(["type": .string("string"), "description": .string("Full UTF-8 file contents to write.")]),
          ]),
          "required": .array([.string("path"), .string("content")]),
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

    let webTools: [NativeToolDefinition] = [
      NativeToolDefinition(
        name: "WebSearch",
        description: "Search the web without Node/Chromium. Returns compact title/URL/snippet results. If blocked by a CAPTCHA/challenge, set open_in_browser: true to open the search in the user's installed browser.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "query": .object(["type": .string("string"), "description": .string("Search query.")]),
            "limit": .object(["type": .string("integer"), "description": .string("Max results to return (default 8, max 15).")]),
            "open_in_browser": .object(["type": .string("boolean"), "description": .string("Open the search directly in the user's preferred installed macOS browser.")]),
          ]),
          "required": .array([.string("query")]),
        ],
        isReadOnly: true
      ),
      NativeToolDefinition(
        name: "WebFetch",
        description: "Fetch a web page (http/https) and return clean compact text, or read the user's active browser tab (use_browser_tab: true) for JS-rendered/signed-in pages via read-only AppleScript.",
        parametersSchema: [
          "type": .string("object"),
          "properties": .object([
            "url": .object(["type": .string("string"), "description": .string("Target http:// or https:// URL (optional when use_browser_tab is true).")]),
            "max_bytes": .object(["type": .string("integer"), "description": .string("Max response text bytes (default 16000, max 64000).")]),
            "open_in_browser": .object(["type": .string("boolean"), "description": .string("Open the URL in the user's preferred installed macOS browser.")]),
            "use_browser_tab": .object(["type": .string("boolean"), "description": .string("Read the rendered text from the active tab of the user's installed browser via AppleScript.")]),
          ]),
          "required": .array([]),
        ],
        isReadOnly: true
      ),
    ]

    var result: [NativeToolDefinition]
    switch mode {
    case .plan:
      result = readOnlyTools + webTools + [bashTool]
    case .askBeforeChanges, .autonomous, .fullAccess:
      result = readOnlyTools + webTools + mutationTools + [bashTool]
    }
    if let allowedToolNames {
      result = result.filter { allowedToolNames.contains($0.name) }
    }
    if includeAgentTool {
      result.append(agentTool)
    }
    return result
  }

  /// Classifies the risk level of a tool call for mode-based approval gating.
  public static func classifyRisk(
    request: ToolCallRequest,
    workspacePath: String
  ) -> ToolRiskLevel {
    let args = request.parsedArguments
    switch request.name {
    case "Read", "Outline":
      let rawPath = (args["path"] as? String) ?? ""
      if !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        if isProtectedVaultPath(rawPath, workspacePath: workspacePath) {
          return .blocked(reason: "Access to ZCode Native encrypted vault files is always blocked.")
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
          return .blocked(reason: "Access to ZCode Native encrypted vault files is always blocked.")
        }
        if (try? resolvePath(rawSub, workspacePath: workspacePath, allowOutsideWorkspace: false)) == nil {
          return .risky(reason: "Searches outside the active workspace (\(rawSub))")
        }
      }
      let trimmedPattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmedPattern == "~" || trimmedPattern.hasPrefix("~/") || trimmedPattern.hasPrefix("/") {
        if isProtectedVaultPath(trimmedPattern, workspacePath: workspacePath) {
          return .blocked(reason: "Access to ZCode Native encrypted vault files is always blocked.")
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
          return .blocked(reason: "Access to ZCode Native encrypted vault files is always blocked.")
        }
        if (try? resolvePath(rawSub, workspacePath: workspacePath, allowOutsideWorkspace: false)) == nil {
          return .risky(reason: "Searches outside the active workspace (\(rawSub))")
        }
      }
      return .readOnly
    case "WebSearch", "WebFetch":
      return .readOnly
    case "Agent":
      let profile = NativeCapabilitiesStore.resolveSubagentProfile(named: args["subagent_type"] as? String)
      return profile.isReadOnly ? .readOnly : .workspaceMutation
    case "Edit", "Write":
      let rawPath = (args["path"] as? String) ?? ""
      if isProtectedVaultPath(rawPath, workspacePath: workspacePath) {
        return .blocked(reason: "Access to ZCode Native encrypted vault files is always blocked.")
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
    case "Read", "Outline", "Glob", "Grep", "WebSearch", "WebFetch":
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
    allowApprovedExternalPaths: Bool = false
  ) async -> NativeToolExecutionResult {
    let started = Date()
    let args = request.parsedArguments
    let allowOutside = allowApprovedExternalPaths || interactionMode == .fullAccess

    switch request.name {
    case "Read":
      return runRead(args: args, workspacePath: workspacePath, tokenMode: tokenMode, allowOutside: allowOutside, started: started)
    case "Outline":
      return runOutline(args: args, workspacePath: workspacePath, allowOutside: allowOutside, started: started)
    case "Glob":
      return runGlob(args: args, workspacePath: workspacePath, tokenMode: tokenMode, allowOutside: allowOutside, started: started)
    case "Grep":
      return runGrep(args: args, workspacePath: workspacePath, tokenMode: tokenMode, allowOutside: allowOutside, started: started)
    case "Edit":
      guard interactionMode.allowsFileMutations else {
        return errorResult(tool: "Edit", summary: (args["path"] as? String) ?? "", message: "Edit is disabled in \(interactionMode.displayName). Switch to Autonomous, Ask before changes, or Full access to modify files.", started: started)
      }
      return runEdit(args: args, workspacePath: workspacePath, allowOutside: allowOutside, started: started)
    case "Write":
      guard interactionMode.allowsFileMutations else {
        return errorResult(tool: "Write", summary: (args["path"] as? String) ?? "", message: "Write is disabled in \(interactionMode.displayName). Switch to Autonomous, Ask before changes, or Full access to create/overwrite files.", started: started)
      }
      return runWrite(args: args, workspacePath: workspacePath, allowOutside: allowOutside, started: started)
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
    case "WebSearch":
      let query = ((args["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let limit = (args["limit"] as? Int) ?? 8
      let openInBrowser = (args["open_in_browser"] as? Bool) ?? false
      let preferredBrowser = (UserDefaults(suiteName: "com.dparksports.zcode.mac") ?? .standard).string(forKey: "zcode.mac.preferredBrowser")
      do {
        let output = try await NativeWebTools.search(
          query: query,
          limit: limit,
          openInBrowser: openInBrowser,
          preferredBrowserRaw: preferredBrowser
        )
        return okResult(tool: "WebSearch", summary: query, raw: output, started: started)
      } catch {
        return errorResult(tool: "WebSearch", summary: query, message: error.localizedDescription, started: started)
      }
    case "WebFetch":
      let urlStr = ((args["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let maxBytes = (args["max_bytes"] as? Int) ?? (tokenMode == .saver ? 12_000 : 16_000)
      let openInBrowser = (args["open_in_browser"] as? Bool) ?? false
      let useBrowserTab = (args["use_browser_tab"] as? Bool) ?? false
      let preferredBrowser = (UserDefaults(suiteName: "com.dparksports.zcode.mac") ?? .standard).string(forKey: "zcode.mac.preferredBrowser")
      do {
        let output = try await NativeWebTools.fetch(
          urlString: urlStr,
          maxBytes: maxBytes,
          openInBrowser: openInBrowser,
          useBrowserTab: useBrowserTab,
          preferredBrowserRaw: preferredBrowser
        )
        let summary = useBrowserTab ? "active browser tab" : urlStr
        return okResult(tool: "WebFetch", summary: summary, raw: output, started: started)
      } catch {
        return errorResult(tool: "WebFetch", summary: urlStr.isEmpty ? "active browser tab" : urlStr, message: error.localizedDescription, started: started)
      }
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
        userInfo: [NSLocalizedDescriptionKey: "Access to ZCode Native encrypted vault files is always blocked."]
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
    started: Date
  ) -> NativeToolExecutionResult {
    let rawPath = (args["path"] as? String) ?? ""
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
            if matches.count >= limit { break }
          }
        }
      }

      matches.sort()
      let (raw, compacted) = OutputCompactor.compactGlobOutput(
        matches: matches,
        limit: limit,
        pattern: pattern,
        mode: tokenMode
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
    let limit = min(200, max(1, (args["limit"] as? Int) ?? 60))

    do {
      let searchTarget: URL
      if let subPath, !subPath.isEmpty {
        searchTarget = try resolvePath(subPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)
      } else {
        searchTarget = URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
      }

      // Fast path: native ripgrep (`rg`) or `git grep` for < 15 ms repository-wide search.
      if let fastHits = runFastSubprocessGrep(
        pattern: pattern,
        workspacePath: workspacePath,
        searchTarget: searchTarget,
        subPath: subPath,
        globFilter: globFilter,
        caseInsensitive: caseInsensitive,
        limit: limit
      ) {
        let (raw, compacted) = OutputCompactor.compactGrepOutput(
          hits: fastHits,
          limit: limit,
          pattern: pattern,
          mode: tokenMode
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
      let fm = FileManager.default
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: searchTarget.path, isDirectory: &isDir) else {
        return errorResult(tool: "Grep", summary: pattern, message: "Target path does not exist.", started: started)
      }

      func scanFile(_ fileURL: URL) {
        guard hits.count < limit else { return }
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
            let trimmedLine = line.count > 220 ? String(line.prefix(220)) + "…" : line
            hits.append("\(rel):\(idx + 1): \(trimmedLine)")
            if hits.count >= limit { break }
          }
        }
      }

      if !isDir.boolValue {
        scanFile(searchTarget)
      } else if let enumerator = fm.enumerator(at: searchTarget, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
        for case let url as URL in enumerator {
          if hits.count >= limit { break }
          let name = url.lastPathComponent
          let entryIsDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
          if entryIsDir {
            if skippedDirectories.contains(name) { enumerator.skipDescendants() }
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
        mode: tokenMode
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
    limit: Int
  ) -> [String]? {
    let fm = FileManager.default
    guard fm.fileExists(atPath: searchTarget.path) else { return nil }

    let rgCandidates = ["/opt/homebrew/bin/rg", "/usr/local/bin/rg", "/usr/bin/rg"]
    let executable: String
    var args: [String] = []

    if let rgPath = rgCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
      executable = rgPath
      args = [
        "--no-heading",
        "--line-number",
        "--with-filename",
        "--color", "never",
        "--max-filesize", "1M",
      ]
      if caseInsensitive { args.append("-i") }
      if let globFilter, !globFilter.isEmpty {
        args.append(contentsOf: ["-g", globFilter])
      }
      for dir in skippedDirectories {
        args.append(contentsOf: ["-g", "!\(dir)"])
      }
      args.append(contentsOf: ["--", pattern])
      if let subPath, !subPath.isEmpty {
        args.append(subPath)
      } else {
        args.append(".")
      }
    } else if fm.fileExists(atPath: "\(workspacePath)/.git") && fm.isExecutableFile(atPath: "/usr/bin/git") {
      // Only use git grep when globFilter is absent or simple (combined subPath+globFilter falls back cleanly)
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
      return []
    }
    guard let text = String(data: data, encoding: .utf8) else { return nil }

    var hits: [String] = []
    hits.reserveCapacity(min(limit, 64))
    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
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
      if hits.count >= limit { break }
    }
    return hits
  }

  private static func runEdit(args: [String: Any], workspacePath: String, allowOutside: Bool, started: Date) -> NativeToolExecutionResult {
    let rawPath = (args["path"] as? String) ?? ""
    guard let oldStr = args["old_string"] as? String, !oldStr.isEmpty,
      let newStr = args["new_string"] as? String
    else {
      return errorResult(tool: "Edit", summary: rawPath, message: "Missing required parameters: old_string and new_string.", started: started)
    }
    let replaceAll = (args["replace_all"] as? Bool) ?? false

    do {
      let url = try resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)
      let content = try String(contentsOf: url, encoding: .utf8)
      var matchCount = 0
      var searchRange = content.startIndex..<content.endIndex
      while let found = content.range(of: oldStr, range: searchRange) {
        matchCount += 1
        searchRange = found.upperBound..<content.endIndex
      }
      if matchCount == 0 {
        return errorResult(tool: "Edit", summary: rawPath, message: "old_string not found in \(rawPath).", started: started)
      }
      if matchCount > 1 && !replaceAll {
        return errorResult(tool: "Edit", summary: rawPath, message: "old_string matched \(matchCount) times in \(rawPath). Provide more context or set replace_all: true.", started: started)
      }

      let updated: String
      if replaceAll {
        updated = content.replacingOccurrences(of: oldStr, with: newStr)
      } else if let range = content.range(of: oldStr) {
        updated = content.replacingCharacters(in: range, with: newStr)
      } else {
        updated = content
      }
      try updated.write(to: url, atomically: true, encoding: .utf8)
      let deltaLines = newStr.split(separator: "\n", omittingEmptySubsequences: false).count
        - oldStr.split(separator: "\n", omittingEmptySubsequences: false).count
      let sign = deltaLines >= 0 ? "+\(deltaLines)" : "\(deltaLines)"
      return okResult(
        tool: "Edit",
        summary: rawPath,
        raw: "Updated \(rawPath) (\(replaceAll ? "\(matchCount) replacements" : "1 replacement"), \(sign) lines).",
        started: started
      )
    } catch {
      return errorResult(tool: "Edit", summary: rawPath, message: error.localizedDescription, started: started)
    }
  }

  private static func runWrite(args: [String: Any], workspacePath: String, allowOutside: Bool, started: Date) -> NativeToolExecutionResult {
    let rawPath = (args["path"] as? String) ?? ""
    guard let content = args["content"] as? String else {
      return errorResult(tool: "Write", summary: rawPath, message: "Missing required parameter: content.", started: started)
    }
    do {
      let url = try resolvePath(rawPath, workspacePath: workspacePath, allowOutsideWorkspace: allowOutside)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try content.write(to: url, atomically: true, encoding: .utf8)
      let lineCount = content.split(separator: "\n", omittingEmptySubsequences: false).count
      return okResult(
        tool: "Write",
        summary: rawPath,
        raw: "Wrote \(rawPath) (\(ByteFormatter.format(content.utf8.count)), \(lineCount) lines).",
        started: started
      )
    } catch {
      return errorResult(tool: "Write", summary: rawPath, message: error.localizedDescription, started: started)
    }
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
