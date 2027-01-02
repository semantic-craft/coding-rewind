// SPDX-License-Identifier: MIT

import AppKit
import CodingRewindCore

final class SnippetMetadataEditorView: RewindView {
    private static let fieldKeys: [WritableKeyPath<SnippetMetadataDraft, String>] = [
        \.title, \.sessionTopic, \.contextSummary, \.keywordsText, \.customTagsText
    ]

    private var original = SnippetMetadataDraft()
    private var draft = SnippetMetadataDraft()
    private var language: AppLanguage?
    private var disabled = false
    private var onSave: (SnippetMetadataPatch) -> Void = { _ in }
    private var onCancel: () -> Void = {}
    private var fields: [RewindField] = []
    private var colors: [SnippetColor: RewindButton] = [:]
    private var roles: [SnippetRole: RewindButton] = [:]
    private let clearColor = RewindButton("") {}
    private let clearRole = RewindButton("") {}
    private let save = RewindButton("", role: .primary) {}
    private let errorLabel = RewindUI.label("", size: 10.5, color: .systemRed, lines: 0)
    private var patch: SnippetMetadataPatch?

    func update(initialDraft: SnippetMetadataDraft, isDisabled: Bool, language: AppLanguage,
                namespace: AXID.MetadataEditor, onSave: @escaping (SnippetMetadataPatch) -> Void,
                onCancel: @escaping () -> Void) {
        self.onSave = onSave
        self.onCancel = onCancel
        disabled = isDisabled
        if self.language == nil {
            original = initialDraft
            draft = initialDraft
        } else if draft == original, initialDraft != original {
            original = initialDraft
            draft = initialDraft
            for (field, key) in zip(fields, Self.fieldKeys) {
                field.reflect(draft[keyPath: key])
            }
        }
        if self.language != language {
            self.language = language
            build(language, namespace)
        }
        validate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if !disabled, let first = fields.first { window?.makeFirstResponder(first) }
    }

    private func build(_ lang: AppLanguage, _ ids: AXID.MetadataEditor) {
        identified(ids.container, role: .group)
        let form = NSStackView.column(spacing: 6)
        let specs: [(String, String, String, WritableKeyPath<SnippetMetadataDraft, String>)] = [
            (AppStrings.metadataTitleLabel(in: lang), AppStrings.metadataTitlePlaceholder(in: lang), ids.title, \.title),
            (AppStrings.metadataSessionLabel(in: lang), AppStrings.metadataSessionPlaceholder(in: lang), ids.session, \.sessionTopic),
            (AppStrings.metadataContextLabel(in: lang), AppStrings.metadataContextPlaceholder(in: lang), ids.context, \.contextSummary),
            (AppStrings.metadataKeywordsLabel(in: lang), AppStrings.metadataKeywordsPlaceholder(in: lang), ids.keywords, \.keywordsText),
            (AppStrings.metadataCustomTagsLabel(in: lang), AppStrings.metadataCustomTagsPlaceholder(in: lang), ids.tags, \.customTagsText)
        ]
        fields = specs.map { label, placeholder, id, key in
            let field = RewindField(placeholder, id: id, label: label)
            field.stringValue = draft[keyPath: key]
            field.change = { [weak self] value in
                self?.draft[keyPath: key] = value
                self?.validate()
            }
            field.submit = { [weak self] in self?.submit() }
            let heading = RewindUI.caption(label)
            heading.widthAnchor.constraint(equalToConstant: 62).isActive = true
            form.appendRow(NSStackView.row([heading, field]))
            return field
        }

        let swatches = NSStackView.row([RewindUI.caption(AppStrings.metadataColorLabel(in: lang))])
        for color in SnippetColor.allCases {
            let name = AppStrings.snippetColorName(color, in: lang)
            let button = RewindButton("", help: name) { [weak self] in
                self?.chooseColor(color)
            }
            button.identified(ids.color(color), label: name)
            button.imagePosition = .imageOnly
            button.contentTintColor = color.tint
            button.widthAnchor.constraint(equalToConstant: 20).isActive = true
            colors[color] = button
            swatches.addArrangedSubview(button)
        }
        clearColor.title = AppStrings.metadataClearColorButton(in: lang)
        clearColor.identified(ids.clearColor, label: AppStrings.metadataClearColorLabel(in: lang))
        clearColor.invoke = { [weak self] in self?.chooseColor(nil) }
        swatches.addArrangedSubview(clearColor)
        swatches.addArrangedSubview(NSView.spring())
        form.appendRow(swatches)

        clearRole.title = AppStrings.metadataClearColorButton(in: lang)
        clearRole.identified(ids.clearRole, label: AppStrings.metadataClearRoleLabel(in: lang))
        clearRole.invoke = { [weak self] in self?.chooseRole(nil) }
        form.appendRow(NSStackView.row([RewindUI.caption(AppStrings.metadataRoleLabel(in: lang)), clearRole, NSView.spring()]))
        let choices = NSStackView.row(spacing: 3)
        choices.distribution = .fillEqually
        for role in SnippetRole.allCases {
            let button = RewindButton(AppStrings.snippetRoleName(role, in: lang), id: ids.role(role), role: .chip) { [weak self] in
                self?.chooseRole(role)
            }
            button.font = .systemFont(ofSize: 10, weight: .medium)
            roles[role] = button
            choices.addArrangedSubview(button)
        }
        form.appendRow(choices)
        form.appendRow(RewindUI.label(AppStrings.metadataCustomTagsPlaceHint(in: lang), size: 10, color: .secondaryLabelColor, lines: 0))
        form.appendRow(errorLabel.identified(ids.error))
        let cancel = RewindButton(AppStrings.cancelButton(in: lang), id: ids.cancel, role: .secondary) { [weak self] in
            self?.onCancel()
        }
        save.title = AppStrings.metadataSaveButton(in: lang)
        save.identified(ids.save)
        save.invoke = { [weak self] in self?.submit() }
        form.appendRow(NSStackView.row([NSView.spring(), cancel, save]))
        install(form.surface())
    }

    private func chooseColor(_ color: SnippetColor?) {
        draft.color = draft.color == color ? nil : color
        validate()
    }

    private func chooseRole(_ role: SnippetRole?) {
        draft.role = draft.role == role ? nil : role
        validate()
    }

    private func validate() {
        guard let language else { return }
        for field in fields { field.isEnabled = !disabled }
        for (color, button) in colors {
            button.isEnabled = !disabled
            let selected = draft.color == color
            button.image = NSImage(systemSymbolName: selected ? "checkmark.circle.fill" : "circle.fill", accessibilityDescription: nil)
            button.select(selected)
        }
        for (role, button) in roles {
            button.isEnabled = !disabled
            button.select(role == draft.role, tint: role.tint)
        }
        clearColor.isHidden = draft.color == nil
        clearRole.isHidden = draft.role == nil
        clearColor.isEnabled = !disabled
        clearRole.isEnabled = !disabled
        do {
            patch = try draft.diffPatch(against: original)
            errorLabel.isHidden = true
        } catch {
            patch = nil
            errorLabel.stringValue = (error as? RewindError)?.localizedDescription(in: language) ?? error.localizedDescription
            errorLabel.isHidden = false
        }
        save.isEnabled = !disabled && patch != nil
    }

    private func submit() {
        guard !disabled, let patch else { return }
        onSave(patch)
    }
}
