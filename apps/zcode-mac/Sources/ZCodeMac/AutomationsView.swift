import Observation
import SwiftUI
import ZCodeCore

@MainActor
@Observable
private final class NewAutomationFormState {
  var name: String = ""
  var prompt: String = ""
  var schedule: AutomationSchedule = .daily
}

struct AutomationsView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel
  private let formState = NewAutomationFormState()

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text("Automations")
            .font(.system(size: 20, weight: .semibold))
          Text("Schedule recurring prompts or run workspace workflows on demand with the Pure Swift Agent.")
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button {
          formState.name = ""
          formState.prompt = ""
          formState.schedule = .daily
          viewModel.showNewAutomationSheet = true
        } label: {
          Label("New Automation", systemImage: "plus")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
      }
      .padding(.horizontal, 24)
      .padding(.top, 20)
      .padding(.bottom, 16)

      Divider()

      ScrollView {
        VStack(alignment: .leading, spacing: 20) {
          // Quick Templates
          VStack(alignment: .leading, spacing: 10) {
            Text("Quick Templates")
              .font(.system(size: 13.5, weight: .semibold))
              .foregroundStyle(.secondary)

            HStack(spacing: 12) {
              templateCard(
                title: "Weekly Summary",
                symbol: "calendar.badge.clock",
                schedule: .weekly,
                prompt: "Summarize git commits, completed tasks, and open TODOs from the past 7 days in this workspace."
              )
              templateCard(
                title: "Daily Build & Test Check",
                symbol: "checkmark.seal",
                schedule: .daily,
                prompt: "Check git status and run the project test suite. Report any failures concisely."
              )
              templateCard(
                title: "Code Hygiene Scan",
                symbol: "sparkles",
                schedule: .weekly,
                prompt: "Scan recently modified files for TODOs, dead code, or subtle bugs and list prioritized fixes."
              )
            }
          }

          // Saved Automations
          VStack(alignment: .leading, spacing: 10) {
            Text("Your Automations (\(viewModel.automations.count))")
              .font(.system(size: 13.5, weight: .semibold))
              .foregroundStyle(.secondary)

            if viewModel.automations.isEmpty {
              VStack(spacing: 8) {
                Image(systemName: "calendar.badge.clock")
                  .font(.system(size: 28, weight: .light))
                  .foregroundStyle(.secondary)
                Text("No automations yet. Pick a template above or click New Automation.")
                  .font(.system(size: 12.5))
                  .foregroundStyle(.secondary)
              }
              .frame(maxWidth: .infinity)
              .padding(.vertical, 36)
              .background(
                RoundedRectangle(cornerRadius: 12)
                  .fill(Color(nsColor: .controlBackgroundColor).opacity(0.45))
              )
            } else {
              ForEach(viewModel.automations) { item in
                automationRow(item)
              }
            }
          }
        }
        .padding(24)
      }
    }
    .background(ZCodeTheme.canvasBackground(colorScheme))
    .sheet(isPresented: $viewModel.showNewAutomationSheet) {
      newAutomationSheet
    }
  }

  private func templateCard(title: String, symbol: String, schedule: AutomationSchedule, prompt: String) -> some View {
    Button {
      formState.name = title
      formState.prompt = prompt
      formState.schedule = schedule
      viewModel.showNewAutomationSheet = true
    } label: {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
          Image(systemName: symbol)
            .font(.system(size: 13))
            .foregroundStyle(Color.accentColor)
          Text(title)
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
        }
        Text(schedule.displayName)
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(12)
      .background(
        RoundedRectangle(cornerRadius: 10)
          .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
          .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
      )
    }
    .buttonStyle(.plain)
  }

  private func automationRow(_ item: NativeAutomation) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: "clock.badge.checkmark")
        .font(.system(size: 15))
        .foregroundStyle(item.isEnabled ? Color.accentColor : .secondary)
        .padding(.top, 2)

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Text(item.name)
            .font(.system(size: 13.5, weight: .semibold))
          Text(item.schedule.displayName)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
          if let last = item.lastRunAt {
            Text("Last run \(last, style: .relative) ago")
              .font(.system(size: 11))
              .foregroundStyle(.tertiary)
          }
        }
        Text(item.prompt)
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
          .lineLimit(2)
        Text(URL(fileURLWithPath: item.workspacePath).lastPathComponent)
          .font(.system(size: 10.5, design: .monospaced))
          .foregroundStyle(.tertiary)
      }

      Spacer()

      Button {
        viewModel.runAutomationNow(id: item.id)
      } label: {
        Label("Run Now", systemImage: "play.fill")
      }
      .buttonStyle(.bordered)
      .controlSize(.small)

      Toggle("", isOn: Binding(
        get: { item.isEnabled },
        set: { _ in viewModel.toggleAutomation(id: item.id) }
      ))
      .toggleStyle(.switch)
      .labelsHidden()

      Button(role: .destructive) {
        viewModel.deleteAutomation(id: item.id)
      } label: {
        Image(systemName: "trash")
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
      .buttonStyle(.plain)
      .help("Delete automation")
    }
    .padding(14)
    .background(
      RoundedRectangle(cornerRadius: 12)
        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    )
  }

  private var newAutomationSheet: some View {
    @Bindable var form = formState
    return VStack(alignment: .leading, spacing: 14) {
      Text("New Automation")
        .font(.system(size: 16, weight: .semibold))

      Form {
        TextField("Name", text: $form.name, prompt: Text("Daily Test Summary"))
        Picker("Schedule", selection: $form.schedule) {
          ForEach(AutomationSchedule.allCases) { sched in
            Text(sched.displayName).tag(sched)
          }
        }
        LabeledContent("Workspace") {
          Text(viewModel.activeWorkspaceName)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 4) {
          Text("Prompt")
            .font(.system(size: 12, weight: .medium))
          TextEditor(text: $form.prompt)
            .font(.system(size: 12.5))
            .frame(minHeight: 90)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
        }
      }
      .formStyle(.grouped)

      HStack {
        Spacer()
        Button("Cancel") {
          viewModel.showNewAutomationSheet = false
        }
        .keyboardShortcut(.cancelAction)
        Button("Create Automation") {
          viewModel.createAutomation(
            name: form.name,
            workspacePath: viewModel.selectedWorkspacePath,
            prompt: form.prompt,
            schedule: form.schedule
          )
          viewModel.showNewAutomationSheet = false
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .disabled(form.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || form.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(18)
    .frame(width: 480)
  }
}
