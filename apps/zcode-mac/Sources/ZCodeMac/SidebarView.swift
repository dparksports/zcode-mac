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
          Button {
            viewModel.selectWorkspace(project.rootPath)
          } label: {
            HStack(spacing: 8) {
              Image(systemName: project.rootPath == viewModel.selectedWorkspacePath ? "folder.fill" : "folder")
                .foregroundStyle(project.rootPath == viewModel.selectedWorkspacePath ? Color.accentColor : .secondary)
              VStack(alignment: .leading, spacing: 1) {
                Text(project.name)
                  .font(.system(size: 13, weight: project.rootPath == viewModel.selectedWorkspacePath ? .semibold : .regular))
                  .lineLimit(1)
                Text(abbreviateHome(project.rootPath))
                  .font(.system(size: 11))
                  .foregroundStyle(.secondary)
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
              Spacer(minLength: 0)
              if project.pinned {
                Image(systemName: "pin.fill")
                  .font(.system(size: 10))
                  .foregroundStyle(.secondary)
              }
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .listRowBackground(
            project.rootPath == viewModel.selectedWorkspacePath
              ? RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07))
              : nil
          )
        }

        Button {
          viewModel.openWorkspacePanel()
        } label: {
          Label("Open Folder…", systemImage: "folder.badge.plus")
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
      } header: {
        Text("Workspaces")
      }

      Section {
        if viewModel.filteredTasks.isEmpty {
          Text("No tasks indexed yet")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        } else {
          ForEach(viewModel.filteredTasks.prefix(30)) { task in
            Button {
              viewModel.selectTask(task)
            } label: {
              HStack(spacing: 8) {
                Image(systemName: task.pinned ? "pin.fill" : (task.source == .native ? "sparkles" : "text.bubble"))
                  .font(.system(size: 11))
                  .foregroundStyle(task.pinned ? Color.orange : (task.source == .native ? Color.accentColor : .secondary))
                VStack(alignment: .leading, spacing: 2) {
                  Text(task.title)
                    .font(.system(size: 12.5, weight: viewModel.selectedTaskID == task.id ? .semibold : .regular))
                    .lineLimit(1)
                  HStack(spacing: 6) {
                    Text(task.mode)
                      .font(.system(size: 10.5, weight: .medium))
                      .foregroundStyle(.secondary)
                    Text("·")
                      .foregroundStyle(.tertiary)
                    Text(task.updatedAt, style: .relative)
                      .font(.system(size: 10.5))
                      .foregroundStyle(.tertiary)
                      .monospacedDigit()
                  }
                }
                Spacer(minLength: 0)
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(
              viewModel.selectedTaskID == task.id
                ? RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.14))
                : nil
            )
          }
        }
      } header: {
        HStack {
          Text("Tasks")
          Spacer()
          Button {
            viewModel.startNewConversation()
          } label: {
            Image(systemName: "square.and.pencil")
              .font(.system(size: 11))
          }
          .buttonStyle(.plain)
          .help("New Task (⌘N)")
        }
      }
    }
    .listStyle(.sidebar)
    .searchable(text: $viewModel.sidebarFilter, placement: .sidebar, prompt: "Filter tasks")
  }

  private func abbreviateHome(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if path.hasPrefix(home) {
      return "~" + path.dropFirst(home.count)
    }
    return path
  }
}
