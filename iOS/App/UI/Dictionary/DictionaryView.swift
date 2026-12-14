import SwiftUI

/// Dictionary: words and names Free Flow should spell right, with optional replacements.
struct DictionaryView: View {
    @ObservedObject private var model = AppDictionaryModel.shared
    @State private var query = ""
    @State private var editing: FFDictionaryEntry?
    @State private var adding = false

    private var filtered: [FFDictionaryEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let sorted = model.entries.sorted { $0.createdAt > $1.createdAt }
        guard !q.isEmpty else { return sorted }
        return sorted.filter {
            $0.phrase.localizedCaseInsensitiveContains(q)
                || ($0.replacement?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: FlowSpacing.s16) {
                    HStack(alignment: .firstTextBaseline) {
                        FlowPageTitle(lead: "Dictionary")
                        Button {
                            adding = true
                        } label: {
                            Label("Add new", systemImage: "plus")
                        }
                        .buttonStyle(FlowButtonStyle(.primary, size: .small))
                        .fixedSize()
                    }
                    Text("Names, jargon and words Free Flow should always spell your way. Add a replacement to swap a phrase for something else.")
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    searchField
                }
                .padding(.top, FlowSpacing.s12)
                .padding(.bottom, FlowSpacing.s8)
                .listRowInsets(EdgeInsets(top: 0, leading: FlowSpacing.s20, bottom: 0, trailing: FlowSpacing.s20))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                if model.entries.isEmpty {
                    emptyState
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else if filtered.isEmpty {
                    Text("No words match \u{201C}\(query)\u{201D}")
                        .flowText(.sm)
                        .foregroundStyle(FlowColor.foregroundTertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, FlowSpacing.s24)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(filtered) { entry in
                        DictionaryRow(entry: entry)
                            .contentShape(Rectangle())
                            .onTapGesture { editing = entry }
                            .listRowBackground(FlowColor.card)
                            .listRowSeparatorTint(FlowColor.border)
                            .listRowInsets(EdgeInsets(top: 0, leading: FlowSpacing.s16, bottom: 0, trailing: FlowSpacing.s16))
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    withAnimation { model.delete(entry) }
                                    AppHaptics.tap()
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button {
                                    editing = entry
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                .tint(FlowColor.neutral600)
                            }
                    }
                }
            } header: {
                if !model.entries.isEmpty {
                    FlowSectionLabel(text: "\(model.entries.count) \(model.entries.count == 1 ? "word" : "words")")
                        .padding(.leading, -FlowSpacing.s4)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(FlowColor.background.ignoresSafeArea())
        .sheet(isPresented: $adding) {
            DictionaryEditSheet(entry: nil) { phrase, replacement in
                model.save(phrase: phrase, replacement: replacement, editing: nil)
            }
        }
        .sheet(item: $editing) { entry in
            DictionaryEditSheet(entry: entry, onDelete: { model.delete(entry) }) { phrase, replacement in
                model.save(phrase: phrase, replacement: replacement, editing: entry)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(FlowColor.foregroundTertiary)
            TextField("Search", text: $query)
                .font(FlowFont.sans(15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(FlowColor.foregroundTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous).fill(FlowColor.backgroundSecondary)
        )
        .overlay(
            RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous).strokeBorder(FlowColor.border, lineWidth: 1)
        )
    }

    private var emptyState: some View {
        VStack(spacing: FlowSpacing.s12) {
            Image(systemName: "character.book.closed")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(FlowColor.foregroundTertiary)
            Text("Your dictionary is empty")
                .flowText(.mdEmph)
                .foregroundStyle(FlowColor.foreground)
            Text("Add names, product terms or anything Free Flow gets wrong. They're fixed after every dictation and passed to cleanup.")
                .flowText(.sm)
                .foregroundStyle(FlowColor.foregroundTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Add your first word") { adding = true }
                .buttonStyle(FlowButtonStyle(.secondary))
                .padding(.top, FlowSpacing.s4)
        }
        .padding(.vertical, FlowSpacing.s32)
        .frame(maxWidth: .infinity)
    }
}

private struct DictionaryRow: View {
    let entry: FFDictionaryEntry

    var body: some View {
        HStack(spacing: FlowSpacing.s8) {
            Text(entry.phrase)
                .flowText(.md)
                .foregroundStyle(FlowColor.foreground)
                .lineLimit(2)
            if let replacement = entry.replacement {
                Image(systemName: "arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(FlowColor.foregroundTertiary)
                Text(replacement)
                    .flowText(.md)
                    .foregroundStyle(FlowColor.foregroundSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Double tap to edit")
    }
}

/// Add / edit sheet: phrase plus an optional replacement.
struct DictionaryEditSheet: View {
    let entry: FFDictionaryEntry?
    var onDelete: (() -> Void)? = nil
    let onSave: (String, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var phrase = ""
    @State private var replacement = ""
    @State private var useReplacement = false
    @FocusState private var focus: Field?

    private enum Field { case phrase, replacement }

    private var canSave: Bool { !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: FlowSpacing.s20) {
                    FlowPageTitle(lead: entry == nil ? "Add to " : "Edit ", italic: entry == nil ? "dictionary" : "word", size: 28)

                    field(title: "Word or phrase", placeholder: "e.g. Parakeet, Alex, SwiftUI", text: $phrase, field: .phrase)

                    Toggle(isOn: $useReplacement.animation(FlowMotion.respecting(FlowMotion.standard))) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Replace with something else")
                                .flowText(.smEmph)
                                .foregroundStyle(FlowColor.foreground)
                            Text("When you say the phrase, Free Flow writes this instead.")
                                .flowText(.xs)
                                .foregroundStyle(FlowColor.foregroundTertiary)
                        }
                    }
                    .tint(FlowColor.toggleOn)

                    if useReplacement {
                        field(title: "Replacement", placeholder: "e.g. my email address", text: $replacement, field: .replacement)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    if let onDelete {
                        Button(role: .destructive) {
                            onDelete()
                            dismiss()
                        } label: {
                            Text("Delete word")
                        }
                        .buttonStyle(FlowButtonStyle(.destructive, fullWidth: true))
                        .padding(.top, FlowSpacing.s8)
                    }
                }
                .padding(FlowSpacing.s20)
            }
            .background(FlowColor.background.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(phrase, useReplacement ? replacement : nil)
                        AppHaptics.success()
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear {
            phrase = entry?.phrase ?? ""
            replacement = entry?.replacement ?? ""
            useReplacement = entry?.replacement != nil
            focus = .phrase
        }
    }

    private func field(title: String, placeholder: String, text: Binding<String>, field: Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .flowText(.xsEmph)
                .foregroundStyle(FlowColor.foregroundSecondary)
            TextField(placeholder, text: text)
                .font(FlowFont.sans(16))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: field)
                .submitLabel(field == .phrase && useReplacement ? .next : .done)
                .onSubmit {
                    if field == .phrase && useReplacement { focus = .replacement }
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(
                    RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous).fill(FlowColor.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: FlowRadius.sm, style: .continuous)
                        .strokeBorder(focus == field ? FlowColor.ring : FlowColor.border, lineWidth: 1)
                )
        }
    }
}
