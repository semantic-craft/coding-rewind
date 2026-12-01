// SPDX-License-Identifier: MIT

import CodingRewindCore
import SwiftUI

@MainActor
struct SnippetMetadataEditorView: View {
    let initialDraft: SnippetMetadataDraft
    let isDisabled: Bool
    let language: AppLanguage
    let accessibilityPrefix: String
    let onSave: @MainActor (SnippetMetadataPatch) -> Void
    let onCancel: @MainActor () -> Void

    @State private var draft: SnippetMetadataDraft
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case title
        case session
        case context
        case keywords
        case tags
    }

    private enum DraftEvaluation {
        case unchanged
        case ready(SnippetMetadataPatch)
        case invalid(String)
    }

    init(
        initialDraft: SnippetMetadataDraft,
        isDisabled: Bool,
        language: AppLanguage,
        accessibilityPrefix: String,
        onSave: @escaping @MainActor (SnippetMetadataPatch) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        self.initialDraft = initialDraft
        self.isDisabled = isDisabled
        self.language = language
        self.accessibilityPrefix = accessibilityPrefix
        self.onSave = onSave
        self.onCancel = onCancel
        self._draft = State(initialValue: initialDraft)
    }

    private var evaluation: DraftEvaluation {
        do {
            if let patch = try draft.diffPatch(against: initialDraft) {
                return .ready(patch)
            }
            return .unchanged
        } catch let error as RewindError {
            return .invalid(error.localizedDescription(in: language))
        } catch {
            return .invalid(error.localizedDescription)
        }
    }

    private var hasChanges: Bool {
        if case .ready = evaluation {
            return true
        }
        return false
    }

    var body: some View {
        let currentEvaluation = evaluation
        VStack(alignment: .leading, spacing: 6) {
            fieldRow(
                label: AppStrings.metadataTitleLabel(in: language),
                placeholder: AppStrings.metadataTitlePlaceholder(in: language),
                text: $draft.title,
                field: .title,
                identifier: "\(accessibilityPrefix).title"
            )
            fieldRow(
                label: AppStrings.metadataSessionLabel(in: language),
                placeholder: AppStrings.metadataSessionPlaceholder(in: language),
                text: $draft.sessionTopic,
                field: .session,
                identifier: "\(accessibilityPrefix).session"
            )
            fieldRow(
                label: AppStrings.metadataContextLabel(in: language),
                placeholder: AppStrings.metadataContextPlaceholder(in: language),
                text: $draft.contextSummary,
                field: .context,
                identifier: "\(accessibilityPrefix).context"
            )
            fieldRow(
                label: AppStrings.metadataKeywordsLabel(in: language),
                placeholder: AppStrings.metadataKeywordsPlaceholder(in: language),
                text: $draft.keywordsText,
                field: .keywords,
                identifier: "\(accessibilityPrefix).keywords"
            )
            fieldRow(
                label: AppStrings.metadataCustomTagsLabel(in: language),
                placeholder: AppStrings.metadataCustomTagsPlaceholder(in: language),
                text: $draft.customTagsText,
                field: .tags,
                identifier: "\(accessibilityPrefix).tags"
            )

            Text(AppStrings.metadataCustomTagsPlaceHint(in: language))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if case .invalid(let errorMessage) = currentEvaluation {
                Text(errorMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(accessibilityPrefix).error")
            }

            HStack(spacing: 8) {
                Spacer(minLength: 4)
                Button(AppStrings.cancelButton(in: language), action: onCancel)
                    .rewindButtonRole(.secondary)
                    .accessibilityIdentifier("\(accessibilityPrefix).cancel")
                Button(AppStrings.metadataSaveButton(in: language), action: submit)
                    .buttonStyle(RewindLaunchButtonStyle())
                    .disabled(isDisabled || !hasChanges)
                    .accessibilityIdentifier("\(accessibilityPrefix).save")
            }
            .padding(.top, 2)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.04))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityPrefix)
        .onAppear {
            focusedField = .title
        }
    }

    private func fieldRow(
        label: String,
        placeholder: String,
        text: Binding<String>,
        field: Field,
        identifier: String
    ) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)
                .lineLimit(1)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
                .disabled(isDisabled)
                .focused($focusedField, equals: field)
                .onSubmit(submit)
                .accessibilityLabel(label)
                .accessibilityIdentifier(identifier)
        }
    }

    private func submit() {
        guard !isDisabled, case .ready(let patch) = evaluation else { return }
        onSave(patch)
    }
}
