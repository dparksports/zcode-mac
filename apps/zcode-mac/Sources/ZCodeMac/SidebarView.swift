import SwiftUI
import ZCodeCore

struct SidebarView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.zcodeFontScale) private var fontScale
  @Bindable var viewModel: AppViewModel

  var body: some View {
    Group {
      if viewModel.activeSection == .settings {
        settingsSidebar
      } else {
        workspaceSidebar
      }
    }
    .background(ZCodeTheme.sidebarBackground(colorScheme))
  }

  // MARK: - 3-Zone Workspace Sidebar (Top Actions · Task List & Projects · User & Settings Footer)

  private var workspaceSidebar: some View {
    VStack(spacing: 0) {
      // Top Primary Actions
      VStack(spacing: 3) {
        Button {
          viewModel.startNewConversation()
        } label: {
          HStack(spacing: 9) {
            Image(systemName: "plus.bubble")
              .font(.system(size: 13.5))
              .frame(width: 18)
            Text("New task")
              .font(.system(size: 13, weight: .medium))
            Spacer()
            Text("⌘ N")
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .contentShape(Rectangle())
          .background(
            RoundedRectangle(cornerRadius: 8)
              .fill(Color.clear)
          )
        }
        .buttonStyle(.plain)

        topNavRow(title: "Automations", symbol: "calendar.badge.clock", section: .automations)
        topNavRow(title: "Plugin Marketplace", symbol: "square.grid.2x2", section: .plugins)
      }
      .padding(.horizontal, 10)
      .padding(.top, 10)
      .padding(.bottom, 8)

      if let notice = viewModel.compatibilityNotice {
        CompatibilityNoticeBanner(notice: notice, report: viewModel.compatibilityReport) {
          viewModel.copyCompatibilityReport()
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
      }

      Divider()
        .opacity(0.5)

      // Inline Task Search when toggled
      if viewModel.showSidebarSearch {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
          TextField("Filter tasks…", text: $viewModel.sidebarFilter)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
          if !viewModel.sidebarFilter.isEmpty {
            Button {
              viewModel.sidebarFilter = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
        .padding(.horizontal, 10)
        .padding(.top, 8)
      }

      // Middle Scrollable Task List & Projects Tree
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 6) {
          // Task list Header (leading chevron + trailing Search & + actions, no duplicate macOS sidebar chevron)
          HStack(spacing: 6) {
            Button {
              withAnimation(.easeInOut(duration: 0.14)) {
                viewModel.toggleTaskListExpanded()
              }
            } label: {
              HStack(spacing: 5) {
                Image(systemName: viewModel.isTaskListExpanded ? "chevron.down" : "chevron.right")
                  .font(.system(size: 9.5, weight: .semibold))
                  .foregroundStyle(.tertiary)
                  .frame(width: 10)
                Text("Task list")
                  .font(.system(size: 11.5, weight: .semibold))
                  .foregroundStyle(.secondary)
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(viewModel.isTaskListExpanded ? "Collapse Task list" : "Expand Task list")

            Spacer()

            Button {
              viewModel.showSidebarSearch.toggle()
              if !viewModel.showSidebarSearch {
                viewModel.sidebarFilter = ""
              }
            } label: {
              Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(viewModel.showSidebarSearch ? Color.accentColor : .secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Search tasks")

            Menu {
              Button {
                viewModel.presentNewProjectSheet()
              } label: {
                Label("New Project…", systemImage: "folder.badge.plus")
              }
              Button {
                viewModel.openWorkspacePanel()
              } label: {
                Label("Open Existing Folder…", systemImage: "folder")
              }
              Divider()
              Button {
                viewModel.startNewUnassignedTask()
              } label: {
                Label("New Task (No Project)", systemImage: "text.bubble")
              }
              Button {
                viewModel.startNewConversation()
              } label: {
                Label("New Task in \(viewModel.activeWorkspaceName)", systemImage: "square.and.pencil")
              }
            } label: {
              Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add Project or New Task")
          }
          .padding(.top, 6)

          if viewModel.isTaskListExpanded {
            ForEach(viewModel.projects) { project in
              projectGroup(project)
            }

            HStack(spacing: 12) {
              Button {
                viewModel.presentNewProjectSheet()
              } label: {
                Label("New Project…", systemImage: "folder.badge.plus")
                  .font(.system(size: 12))
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)

              Button {
                viewModel.openWorkspacePanel()
              } label: {
                Label("Open Folder…", systemImage: "folder")
                  .font(.system(size: 12))
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
            }
            .padding(.top, 4)
            .padding(.bottom, 6)
          }

          Divider()
            .opacity(0.4)
            .padding(.vertical, 2)

          // Bottom Collapsible "Tasks" Category (unassigned / ~/.zcode/workspace/default, matching ZCode 4.2.0)
          HStack(spacing: 6) {
            Button {
              withAnimation(.easeInOut(duration: 0.14)) {
                viewModel.toggleTasksSectionExpanded()
              }
            } label: {
              HStack(spacing: 5) {
                Image(systemName: viewModel.isTasksSectionExpanded ? "chevron.down" : "chevron.right")
                  .font(.system(size: 9.5, weight: .semibold))
                  .foregroundStyle(.tertiary)
                  .frame(width: 10)
                Text("Tasks")
                  .font(.system(size: 11.5, weight: .semibold))
                  .foregroundStyle(.secondary)
                if !viewModel.unassignedTasks.isEmpty {
                  Text("\(viewModel.unassignedTasks.count)")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                }
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
            Button {
              viewModel.startNewUnassignedTask()
            } label: {
              Image(systemName: "square.and.pencil")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New Task (unassigned)")
          }

          if viewModel.isTasksSectionExpanded {
            let unassigned = viewModel.unassignedTasks
            if unassigned.isEmpty {
              Button {
                viewModel.startNewUnassignedTask()
              } label: {
                HStack(spacing: 6) {
                  Image(systemName: "plus.circle")
                    .font(.system(size: 10.5))
                  Text(viewModel.sidebarFilter.isEmpty ? "New task" : "No matching tasks")
                    .font(.system(size: 11.5))
                }
                .foregroundStyle(.tertiary)
                .padding(.leading, 8)
              }
              .buttonStyle(.plain)
            } else {
              ForEach(unassigned.prefix(30)) { task in
                sidebarTaskRow(
                  task,
                  leadingPadding: 8,
                  newTaskAction: { viewModel.startNewUnassignedTask() },
                  newTaskLabel: "New Task"
                )
              }
            }
          }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
      }
      .background(ZCodeTheme.sidebarBackground(colorScheme))

      Divider()
        .opacity(0.5)

      // Bottom Pinned User Profile & Settings Footer
      HStack(spacing: 8) {
        Button {
          viewModel.showUserMenuPopover.toggle()
        } label: {
          HStack(spacing: 8) {
            Text(viewModel.activeUserInitial)
              .font(.system(size: 12, weight: .semibold))
              .foregroundStyle(.white)
              .frame(width: 24, height: 24)
              .background(Circle().fill(Color.green.opacity(0.82)))

            Text(viewModel.activeUserDisplayName)
              .font(.system(size: 12.5, weight: .medium))
              .lineLimit(1)
              .truncationMode(.tail)

            Spacer(minLength: 0)
          }
          .padding(.horizontal, 6)
          .padding(.vertical, 5)
          .contentShape(Rectangle())
          .background(
            RoundedRectangle(cornerRadius: 8)
              .fill(viewModel.showUserMenuPopover ? Color.primary.opacity(0.08) : Color.clear)
          )
        }
        .buttonStyle(.plain)
        .popover(isPresented: $viewModel.showUserMenuPopover, arrowEdge: .top) {
          UserAccountPopoverView(viewModel: viewModel)
        }

        Button {
          viewModel.openInAppSettings(.general)
        } label: {
          Image(systemName: "gearshape")
            .font(.system(size: 13.5))
            .foregroundStyle(.secondary)
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open Settings")
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 8)
    }
    .sheet(isPresented: $viewModel.showNewProjectSheet) {
      NewProjectSheetView(viewModel: viewModel)
    }
  }

  private func topNavRow(title: String, symbol: String, section: WorkspaceSection) -> some View {
    let isActive = viewModel.activeSection == section
    return Button {
      viewModel.activeSection = section
    } label: {
      HStack(spacing: 9) {
        Image(systemName: symbol)
          .font(.system(size: 13.5))
          .frame(width: 18)
        Text(title)
          .font(.system(size: 13, weight: isActive ? .semibold : .medium))
        Spacer()
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 7)
      .contentShape(Rectangle())
      .background(
        RoundedRectangle(cornerRadius: 8)
          .fill(isActive ? Color.primary.opacity(0.10) : Color.clear)
      )
    }
    .buttonStyle(.plain)
  }

  // MARK: - In-App Settings Sidebar (Back to Workspace · Search · Basics / Agent capabilities / Data & stats)

  private var settingsSidebar: some View {
    VStack(spacing: 0) {
      VStack(spacing: 8) {
        Button {
          viewModel.returnToWorkspace()
        } label: {
          HStack(spacing: 8) {
            Image(systemName: "arrow.left")
              .font(.system(size: 12, weight: .semibold))
            Text("Back to workspace")
              .font(.system(size: 12.5, weight: .medium))
            Spacer()
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 7)
          .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)

        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
          TextField("Search settings", text: $viewModel.settingsSearchQuery)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
          if !viewModel.settingsSearchQuery.isEmpty {
            Button {
              viewModel.settingsSearchQuery = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
          RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
      }
      .padding(.horizontal, 10)
      .padding(.top, 10)
      .padding(.bottom, 6)

      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          ForEach(SettingsSectionCategory.allCases) { category in
            let sections = AppSettingsSection.sections(in: category, matching: viewModel.settingsSearchQuery)
            if !sections.isEmpty {
              VStack(alignment: .leading, spacing: 2) {
                Text(category.title)
                  .font(.system(size: 11, weight: .semibold))
                  .foregroundStyle(.secondary)
                  .padding(.horizontal, 10)
                  .padding(.bottom, 3)

                ForEach(sections) { section in
                  let isSelected = viewModel.selectedSettingsSection == section
                  Button {
                    viewModel.selectedSettingsSection = section
                  } label: {
                    HStack(spacing: 9) {
                      Image(systemName: section.symbolName)
                        .font(.system(size: 13))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .frame(width: 18)
                      Text(section.title)
                        .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(.primary)
                      Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6.5)
                    .contentShape(Rectangle())
                    .background(
                      RoundedRectangle(cornerRadius: 8)
                        .fill(isSelected ? Color.primary.opacity(0.10) : Color.clear)
                    )
                  }
                  .buttonStyle(.plain)
                }
              }
            }
          }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
      }
    }
  }

  @ViewBuilder
  private func projectGroup(_ project: WorkspaceProject) -> some View {
    let isSelected = project.rootPath == viewModel.selectedWorkspacePath
    let isExpanded = viewModel.expandedProjectPaths.contains(project.rootPath)
      || !viewModel.sidebarFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let projectTasks = viewModel.filteredTasks(forWorkspace: project.rootPath)

    // Project Header Row
    HStack(spacing: 6) {
      Button {
        viewModel.toggleProjectExpanded(project.rootPath)
      } label: {
        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
          .font(.system(size: 9.5, weight: .semibold))
          .foregroundStyle(.tertiary)
          .frame(width: 12, height: 14)
      }
      .buttonStyle(.plain)

      Button {
        viewModel.selectWorkspace(project.rootPath)
      } label: {
        HStack(spacing: 7) {
          Image(systemName: isSelected ? "folder.fill" : "folder")
            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
          VStack(alignment: .leading, spacing: 1) {
            Text(project.name)
              .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
              .lineLimit(1)
            Text(abbreviateHome(project.rootPath))
              .font(.system(size: 10.5))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if project.pinned {
        Image(systemName: "pin.fill")
          .font(.system(size: 9.5))
          .foregroundStyle(.orange)
      }

      if isExpanded {
        Button {
          viewModel.startNewTask(inWorkspace: project.rootPath)
        } label: {
          Image(systemName: "square.and.pencil")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("New Task in \(project.name)")
      } else if let latestDate = projectTasks.map(\.updatedAt).max() {
        Text(RelativeAgeFormatter.compact(latestDate))
          .font(.system(size: 10.5 * fontScale))
          .foregroundStyle(isSelected ? Color.secondary : Color.primary.opacity(0.38))
          .monospacedDigit()
          .help("Last updated \(RelativeAgeFormatter.ago(latestDate))")
      }
    }
    .listRowBackground(
      isSelected
        ? RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07))
        : nil
    )
    .contextMenu {
      Button {
        viewModel.startNewTask(inWorkspace: project.rootPath)
      } label: {
        Label("New Task", systemImage: "square.and.pencil")
      }
      Button {
        viewModel.togglePinProject(project)
      } label: {
        Label(project.pinned ? "Unpin Project" : "Pin Project", systemImage: project.pinned ? "pin.slash" : "pin")
      }
      Button {
        viewModel.revealInFinder(project.rootPath)
      } label: {
        Label("Reveal in Finder", systemImage: "finder")
      }
      Divider()
      Button(role: .destructive) {
        viewModel.removeProjectFromSidebar(project)
      } label: {
        Label("Remove from Sidebar", systemImage: "trash")
      }
    }

    // Nested Tasks Under This Project
    if isExpanded {
      if projectTasks.isEmpty {
        Button {
          viewModel.startNewTask(inWorkspace: project.rootPath)
        } label: {
          HStack(spacing: 6) {
            Image(systemName: "plus.circle")
              .font(.system(size: 10.5))
            Text("New task in \(project.name)")
              .font(.system(size: 11.5))
          }
          .foregroundStyle(.tertiary)
          .padding(.leading, 22)
        }
        .buttonStyle(.plain)
      } else {
        ForEach(projectTasks.prefix(15)) { task in
          sidebarTaskRow(
            task,
            leadingPadding: 20,
            newTaskAction: { viewModel.startNewTask(inWorkspace: project.rootPath) },
            newTaskLabel: "New Task in \(project.name)"
          )
        }
      }
    }
  }

  private func sidebarTaskRow(
    _ task: TaskRecord,
    leadingPadding: CGFloat,
    newTaskAction: @escaping () -> Void,
    newTaskLabel: String
  ) -> some View {
    let isSelected = viewModel.selectedTaskID == task.id
    return Button {
      viewModel.selectTask(task)
    } label: {
      HStack(spacing: 8) {
        if task.pinned {
          Image(systemName: "pin.fill")
            .font(.system(size: 10 * fontScale))
            .foregroundStyle(Color.orange)
        }
        Text(task.title)
          .font(.system(size: 12.5 * fontScale, weight: isSelected ? .medium : .regular))
          .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.84))
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 8)
        if viewModel.armedResumeSessionIDs.contains(task.id) {
          // Auto-Pilot: this task has an armed durable resume waiting for its quota window.
          Image(systemName: "clock.arrow.circlepath")
            .font(.system(size: 10 * fontScale))
            .foregroundStyle(Color.accentColor)
            .help("Auto-Pilot: an armed resume is waiting for the quota window")
        }
        if viewModel.runningSessionIDs.contains(task.id) {
          ProgressView()
            .controlSize(.mini)
            .scaleEffect(0.72)
            .frame(width: 12, height: 12)
        }
        Text(RelativeAgeFormatter.compact(task.updatedAt))
          .font(.system(size: 10.5 * fontScale))
          .foregroundStyle(isSelected ? Color.secondary : Color.primary.opacity(0.38))
          .monospacedDigit()
      }
      .padding(.leading, leadingPadding)
      .padding(.trailing, 8)
      .padding(.vertical, 5.5)
      .background(
        RoundedRectangle(cornerRadius: 7)
          .fill(isSelected ? Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.08) : Color.clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help("\(task.title)\n\(AgentInteractionMode.displayLabel(forTaskMode: task.mode, source: task.source)) · updated \(RelativeAgeFormatter.ago(task.updatedAt))")
    .contextMenu {
      if task.source == .native {
        Button(role: .destructive) {
          viewModel.deleteNativeTask(task)
        } label: {
          Label("Delete Task", systemImage: "trash")
        }
      }
      Button {
        newTaskAction()
      } label: {
        Label(newTaskLabel, systemImage: "square.and.pencil")
      }
    }
  }

  private func abbreviateHome(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if path.hasPrefix(home) {
      return "~" + path.dropFirst(home.count)
    }
    return path
  }
}

private struct NewProjectSheetView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("New Project")
        .font(.system(size: 16, weight: .semibold))

      Form {
        TextField("Project Name", text: $viewModel.newProjectName, prompt: Text("my-app"))
          .onSubmit { viewModel.createNewProject() }

        HStack {
          TextField("Parent Folder", text: $viewModel.newProjectParentPath)
          Button("Browse…") {
            viewModel.browseNewProjectParentPanel()
          }
        }

        Toggle("Initialize Git repository (`git init`)", isOn: $viewModel.newProjectInitGit)
      }
      .formStyle(.grouped)

      if let err = viewModel.newProjectError {
        Text(err)
          .font(.system(size: 11.5))
          .foregroundStyle(.red)
      }

      HStack {
        Spacer()
        Button("Cancel") {
          viewModel.showNewProjectSheet = false
        }
        .keyboardShortcut(.cancelAction)
        Button("Create Project") {
          viewModel.createNewProject()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .disabled(viewModel.newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(18)
    .frame(width: 440)
  }
}

private struct UserAccountPopoverView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      // User Header
      HStack(spacing: 10) {
        Text(viewModel.activeUserInitial)
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 34, height: 34)
          .background(Circle().fill(Color.green.opacity(0.82)))

        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            Text(viewModel.activeUserDisplayName)
              .font(.system(size: 13.5, weight: .semibold))
              .lineLimit(1)
            if let badge = viewModel.activePlanBadge {
              Text(badge)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
          }
          if let userID = viewModel.activeUserID, !userID.isEmpty {
            HStack(spacing: 4) {
              Text("ID: \(userID)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
              Button {
                viewModel.copyActiveUserID()
              } label: {
                Image(systemName: "doc.on.doc")
                  .font(.system(size: 10))
                  .foregroundStyle(.secondary)
              }
              .buttonStyle(.plain)
              .help("Copy account ID")
            }
          } else {
            Text(viewModel.activeAuthSummary)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
          }
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 6)

      Divider()

      // Appearance & Quick Navigation
      Menu {
        ForEach(AppThemePreference.allCases) { theme in
          Button {
            viewModel.setAppTheme(theme)
          } label: {
            if viewModel.appTheme == theme {
              Label(theme.displayName, systemImage: "checkmark")
            } else {
              Label(theme.displayName, systemImage: theme.symbolName)
            }
          }
        }
      } label: {
        popoverRowLabel(title: "App theme", symbol: "paintpalette", trailing: viewModel.appTheme.displayName)
      }
      .menuStyle(.borderlessButton)

      Menu {
        ForEach(InterfaceZoomLevel.allCases) { zoom in
          Button {
            viewModel.setInterfaceZoom(zoom)
          } label: {
            if viewModel.interfaceZoom == zoom {
              Label(zoom.displayName, systemImage: "checkmark")
            } else {
              Text(zoom.displayName)
            }
          }
        }
      } label: {
        popoverRowLabel(title: "Interface zoom", symbol: "plus.magnifyingglass", trailing: viewModel.interfaceZoom.displayName)
      }
      .menuStyle(.borderlessButton)

      Divider()

      Button {
        viewModel.openInAppSettings(.usageStats)
      } label: {
        popoverRowLabel(title: "Usage stats", symbol: "chart.bar", trailing: nil)
      }
      .buttonStyle(.plain)

      Button {
        viewModel.openInAppSettings(.general)
      } label: {
        popoverRowLabel(title: "All settings", symbol: "gearshape", trailing: nil)
      }
      .buttonStyle(.plain)

      Divider()

      if viewModel.zaiAccount != nil || viewModel.bigmodelAccount != nil {
        Button {
          viewModel.disconnectActiveAccount()
        } label: {
          popoverRowLabel(title: "Disconnect", symbol: "rectangle.portrait.and.arrow.right", trailing: nil)
        }
        .buttonStyle(.plain)
      } else {
        Button {
          viewModel.showUserMenuPopover = false
          viewModel.startOAuthLogin(provider: .zai)
        } label: {
          popoverRowLabel(title: "Sign in with Z.AI", symbol: "person.badge.key", trailing: nil)
        }
        .buttonStyle(.plain)
      }
    }
    .padding(10)
    .frame(width: 268)
  }

  private func popoverRowLabel(title: String, symbol: String, trailing: String?) -> some View {
    HStack(spacing: 9) {
      Image(systemName: symbol)
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .frame(width: 18)
      Text(title)
        .font(.system(size: 13))
        .foregroundStyle(.primary)
      Spacer()
      if let trailing {
        Text(trailing)
          .font(.system(size: 11.5))
          .foregroundStyle(.tertiary)
        Image(systemName: "chevron.right")
          .font(.system(size: 10))
          .foregroundStyle(.tertiary)
      }
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 5.5)
    .contentShape(Rectangle())
  }
}

@MainActor
@Observable
private final class CompatibilityBannerState {
  var copied = false
}

/// Shown when ZCode's on-disk schema is newer than this build was verified with, so an updated ZCode
/// never degrades into a quietly empty sidebar. Offers the plain-text compatibility report for bug reports.
private struct CompatibilityNoticeBanner: View {
  let notice: String
  let report: ZCodeCompatibilityReport
  let onCopyReport: () -> Void
  private let state = CompatibilityBannerState()

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .font(.system(size: 12))
        .foregroundStyle(.orange)
        .padding(.top, 1)
      VStack(alignment: .leading, spacing: 6) {
        Text(notice)
          .font(.system(size: 11))
          .lineSpacing(1.5)
          .fixedSize(horizontal: false, vertical: true)
        Button {
          onCopyReport()
          state.copied = true
        } label: {
          Label(state.copied ? "Report copied" : "Copy report", systemImage: state.copied ? "checkmark" : "doc.on.doc")
            .font(.system(size: 11, weight: .medium))
        }
        .buttonStyle(.link)
      }
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35), lineWidth: 1))
    .help(report.plainText)
  }
}
