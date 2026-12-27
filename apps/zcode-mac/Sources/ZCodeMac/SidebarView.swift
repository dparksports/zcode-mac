import SwiftUI
import ZCodeCore

struct SidebarView: View {
  @Bindable var viewModel: AppViewModel

  var body: some View {
    List {
      Section {
        ForEach(WorkspaceSection.allCases) { section in
          Button {
            viewModel.activeSection = section
          } label: {
            Label(section.title, systemImage: section.symbolName)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.vertical, 2)
          }
          .buttonStyle(.plain)
          .listRowBackground(
            viewModel.activeSection == section
              ? RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.16))
              : nil
          )
        }
      }

      Section {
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
        .padding(.top, 2)
      } header: {
        HStack {
          Text("Projects & Tasks")
          Spacer()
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
              viewModel.startNewConversation()
            } label: {
              Label("New Task in \(viewModel.activeWorkspaceName)", systemImage: "square.and.pencil")
            }
          } label: {
            Image(systemName: "plus")
              .font(.system(size: 11, weight: .semibold))
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          .help("Add Project or New Task")
        }
      }
    }
    .listStyle(.sidebar)
    .searchable(text: $viewModel.sidebarFilter, placement: .sidebar, prompt: "Filter tasks")
    .sheet(isPresented: $viewModel.showNewProjectSheet) {
      NewProjectSheetView(viewModel: viewModel)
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

      Button {
        viewModel.startNewTask(inWorkspace: project.rootPath)
      } label: {
        Image(systemName: "square.and.pencil")
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .help("New Task in \(project.name)")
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
          Button {
            viewModel.selectTask(task)
          } label: {
            HStack(spacing: 7) {
              Image(systemName: task.pinned ? "pin.fill" : (task.source == .native ? "sparkles" : "text.bubble"))
                .font(.system(size: 10.5))
                .foregroundStyle(task.pinned ? Color.orange : (task.source == .native ? Color.accentColor : .secondary))
              VStack(alignment: .leading, spacing: 1.5) {
                Text(task.title)
                  .font(.system(size: 12, weight: viewModel.selectedTaskID == task.id ? .semibold : .regular))
                  .lineLimit(1)
                HStack(spacing: 5) {
                  Text(task.mode)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                  Text("·")
                    .foregroundStyle(.tertiary)
                  Text(task.updatedAt, style: .relative)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                }
              }
              Spacer(minLength: 0)
            }
            .padding(.leading, 20)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .listRowBackground(
            viewModel.selectedTaskID == task.id
              ? RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.14))
              : nil
          )
          .contextMenu {
            if task.source == .native {
              Button(role: .destructive) {
                viewModel.deleteNativeTask(task)
              } label: {
                Label("Delete Task", systemImage: "trash")
              }
            }
            Button {
              viewModel.startNewTask(inWorkspace: project.rootPath)
            } label: {
              Label("New Task in \(project.name)", systemImage: "square.and.pencil")
            }
          }
        }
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
