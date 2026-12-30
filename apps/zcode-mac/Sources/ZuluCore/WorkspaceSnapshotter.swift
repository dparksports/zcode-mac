import Foundation

public enum WorkspaceSnapshotter {
  public static let maxSnapshotBytes = 1024

  private static let ignoredNames: Set<String> = [
    ".git", "node_modules", ".build", ".swiftpm", "dist", "build", "out",
    ".next", ".nuxt", "target", "__pycache__", ".venv", "venv", ".DS_Store",
    ".turbo", ".cache", ".e2e-cache", ".e2e-artifacts",
  ]

  public static func capture(workspacePath: String) -> WorkspaceSnapshot {
    let url = URL(fileURLWithPath: workspacePath).standardizedFileURL
    let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path

    // Safety guard: never scan the entire user home directory or root.
    if url.path == homePath || url.path == "/" {
      let msg = "Workspace snapshot skipped for broad directory: \(url.path)"
      return WorkspaceSnapshot(workspacePath: url.path, gitBranch: nil, dirtyFileCount: 0, text: msg)
    }

    let (branch, dirtyCount) = readGitSummary(at: url)
    let treeLines = scanTwoLevelTree(at: url)
    let scripts = detectScripts(at: url)

    var sections: [String] = []
    sections.append("workspace: \(url.lastPathComponent)")
    if let branch {
      sections.append("git: \(branch) (\(dirtyCount) modified)")
    }
    if !scripts.isEmpty {
      sections.append("scripts: \(scripts.joined(separator: ", "))")
    }
    if !treeLines.isEmpty {
      sections.append("layout:\n" + treeLines.joined(separator: "\n"))
    }

    let joined = clampBytes(sections.joined(separator: "\n"), limit: maxSnapshotBytes)
    return WorkspaceSnapshot(
      workspacePath: url.path,
      gitBranch: branch,
      dirtyFileCount: dirtyCount,
      text: joined
    )
  }

  private static func scanTwoLevelTree(at root: URL) -> [String] {
    let fm = FileManager.default
    guard let topItems = try? fm.contentsOfDirectory(
      at: root,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else { return [] }

    let sortedTop = topItems
      .filter { !ignoredNames.contains($0.lastPathComponent) }
      .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

    var lines: [String] = []
    for item in sortedTop.prefix(18) {
      let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
      if isDir {
        let children = (try? fm.contentsOfDirectory(
          at: item,
          includingPropertiesForKeys: [.isDirectoryKey],
          options: [.skipsHiddenFiles]
        )) ?? []
        let childNames = children
          .map(\.lastPathComponent)
          .filter { !ignoredNames.contains($0) }
          .sorted()
        let preview = childNames.prefix(6).joined(separator: ", ")
        let suffix = childNames.count > 6 ? ", +\(childNames.count - 6)" : ""
        lines.append("  \(item.lastPathComponent)/\(preview.isEmpty ? "" : " [\(preview)\(suffix)]")")
      } else {
        lines.append("  \(item.lastPathComponent)")
      }
    }
    if sortedTop.count > 18 {
      lines.append("  ... +\(sortedTop.count - 18) entries")
    }
    return lines
  }

  private static func detectScripts(at root: URL) -> [String] {
    var found: [String] = []
    let pkgJSON = root.appendingPathComponent("package.json")
    if let data = try? Data(contentsOf: pkgJSON),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let scripts = obj["scripts"] as? [String: String]
    {
      let preferred = ["dev", "build", "test", "typecheck", "lint", "fmt:check"]
      for key in preferred where scripts[key] != nil {
        found.append("pnpm \(key)")
      }
      if found.isEmpty {
        found.append(contentsOf: scripts.keys.sorted().prefix(5).map { "pnpm \($0)" })
      }
    }

    if FileManager.default.fileExists(atPath: root.appendingPathComponent("Package.swift").path) {
      found.append(contentsOf: ["swift build", "swift test"])
    }
    if FileManager.default.fileExists(atPath: root.appendingPathComponent("Cargo.toml").path) {
      found.append(contentsOf: ["cargo build", "cargo test"])
    }
    if FileManager.default.fileExists(atPath: root.appendingPathComponent("go.mod").path) {
      found.append("go test ./...")
    }
    return Array(found.prefix(8))
  }

  private static func readGitSummary(at root: URL) -> (String?, Int) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", root.path, "status", "--porcelain=v1", "-b"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else {
        return (nil, 0)
      }
      let lines = text.split(separator: "\n").map(String.init)
      guard let first = lines.first, first.hasPrefix("## ") else { return (nil, 0) }
      let branchRaw = String(first.dropFirst(3))
      let branch = branchRaw.components(separatedBy: "...").first ?? branchRaw
      return (branch, max(0, lines.count - 1))
    } catch {
      return (nil, 0)
    }
  }

  private static func clampBytes(_ text: String, limit: Int) -> String {
    let bytes = Array(text.utf8)
    guard bytes.count > limit else { return text }
    let suffix = "\n...(truncated)"
    let keep = max(0, limit - suffix.utf8.count)
    return String(decoding: bytes.prefix(keep), as: UTF8.self) + suffix
  }
}
