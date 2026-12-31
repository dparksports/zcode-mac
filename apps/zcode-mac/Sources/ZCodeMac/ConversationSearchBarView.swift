import SwiftUI
import ZCodeCore

/// Inline conversation search bar (`⌘F` This Chat / `⇧⌘F` All Chats) supporting
/// exact Keyword search and on-device Semantic search with jump-to-message navigation.
struct ConversationSearchBarView: View {
  @Environment(\.colorScheme) private var colorScheme
  @Bindable var viewModel: AppViewModel

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)

          TextField(
            viewModel.conversationSearchMode == .semantic
              ? "Semantic search (concepts, synonyms, or keywords)…"
              : "Search keywords…",
            text: $viewModel.conversationSearchQuery
          )
          .textFieldStyle(.plain)
          .font(.system(size: 12.5))
          .onSubmit {
            if !viewModel.conversationSearchHits.isEmpty {
              viewModel.stepSearchHit(delta: 1)
            } else {
              viewModel.scheduleConversationSearch()
            }
          }

          if !viewModel.conversationSearchQuery.isEmpty {
            Button {
              viewModel.conversationSearchQuery = ""
              viewModel.scheduleConversationSearch()
            } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(ZCodeTheme.elevatedSurface(colorScheme))
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ZCodeTheme.hairlineBorder(colorScheme), lineWidth: 0.75)
            )
        )

        Picker("Scope", selection: $viewModel.conversationSearchScope) {
          ForEach(ConversationSearchScope.allCases) { scope in
            Text(scope.displayName).tag(scope)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 146)

        Picker("Mode", selection: $viewModel.conversationSearchMode) {
          ForEach(ConversationSearchMode.allCases) { mode in
            Text(mode.displayName).tag(mode)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 146)

        if viewModel.isSearchingConversations {
          ProgressView()
            .controlSize(.small)
            .frame(width: 24)
        } else if !viewModel.conversationSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          let total = viewModel.conversationSearchHits.count
          Text(total == 0 ? "0" : "\(viewModel.activeSearchHitIndex + 1)/\(total)")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(minWidth: 34)
        }

        HStack(spacing: 2) {
          Button {
            viewModel.stepSearchHit(delta: -1)
          } label: {
            Image(systemName: "chevron.up")
              .font(.system(size: 11, weight: .semibold))
          }
          .buttonStyle(.plain)
          .disabled(viewModel.conversationSearchHits.isEmpty)
          .help("Previous match")

          Button {
            viewModel.stepSearchHit(delta: 1)
          } label: {
            Image(systemName: "chevron.down")
              .font(.system(size: 11, weight: .semibold))
          }
          .buttonStyle(.plain)
          .disabled(viewModel.conversationSearchHits.isEmpty)
          .help("Next match")
        }
        .padding(.horizontal, 4)

        Button {
          viewModel.closeConversationSearch()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.escape, modifiers: [])
        .help("Close search (Esc)")
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 8)
      .background(ZCodeTheme.sidebarBackground(colorScheme).opacity(0.95))

      let trimmedQuery = viewModel.conversationSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmedQuery.isEmpty && !viewModel.isSearchingConversations {
        if viewModel.didFallbackToSemanticSearch {
          HStack(spacing: 6) {
            Image(systemName: "sparkles")
              .font(.system(size: 11))
              .foregroundStyle(ZCodeTheme.accent)
            let count = viewModel.conversationSearchHits.count
            Text("0 exact matches for \"\(trimmedQuery)\" — showing \(count) semantic \(count == 1 ? "match" : "matches") instead.")
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
              .lineLimit(1)
            Spacer()
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 5)
          .background(ZCodeTheme.accent.opacity(0.07))
        } else if viewModel.conversationSearchHits.isEmpty {
          HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
            Text("0 exact or semantic matches found for \"\(trimmedQuery)\".")
              .font(.system(size: 11.5))
              .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
              .lineLimit(1)
            Spacer()
          }
          .padding(.horizontal, 14)
          .padding(.vertical, 5)
          .background(ZCodeTheme.elevatedSurface(colorScheme).opacity(0.6))
        }
      }

      if !viewModel.conversationSearchHits.isEmpty && viewModel.conversationSearchScope == .all {
        Divider()
          .opacity(0.5)
        ScrollView(.vertical) {
          LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(Array(viewModel.conversationSearchHits.prefix(25).enumerated()), id: \.element.id) { idx, hit in
              let isSelected = idx == viewModel.activeSearchHitIndex
              Button {
                viewModel.jumpToSearchHit(hit)
              } label: {
                HStack(alignment: .top, spacing: 8) {
                  Image(systemName: hit.role == .user ? "person.fill" : "sparkles")
                    .font(.system(size: 10.5))
                    .foregroundStyle(hit.role == .user ? ZCodeTheme.minimapPromptMarker(colorScheme) : .secondary)
                    .padding(.top, 2)

                  VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                      Text(hit.sessionTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ZCodeTheme.textPrimary(colorScheme))
                        .lineLimit(1)
                      if hit.isSemanticMatch {
                        Text("Semantic")
                          .font(.system(size: 9.5, weight: .medium))
                          .foregroundStyle(ZCodeTheme.accent)
                          .padding(.horizontal, 5)
                          .padding(.vertical, 1)
                          .background(Capsule().fill(ZCodeTheme.accent.opacity(0.12)))
                      }
                      Spacer()
                      Text(RelativeAgeFormatter.compact(hit.timestamp))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    }
                    Text(ZCodeTheme.highlightedAttributedString(hit.snippet, terms: hit.matchedTerms, scheme: colorScheme))
                      .font(.system(size: 11))
                      .foregroundStyle(ZCodeTheme.textSecondary(colorScheme))
                      .lineLimit(2)
                  }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                  RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.11) : Color.clear)
                )
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.horizontal, 6)
          .padding(.vertical, 4)
        }
        .frame(maxHeight: 220)
        .background(ZCodeTheme.canvasBackground(colorScheme))
      }
    }
    .onChange(of: viewModel.conversationSearchQuery) { _, _ in
      viewModel.scheduleConversationSearch()
    }
    .onChange(of: viewModel.conversationSearchMode) { _, _ in
      viewModel.scheduleConversationSearch()
    }
    .onChange(of: viewModel.conversationSearchScope) { _, _ in
      viewModel.scheduleConversationSearch()
    }
  }
}
