import SwiftUI

struct TextEditorSheet: View {
    @Bindable var state: BrowserState
    @State private var showDiscardAlert = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            editorContent
            Divider()
            footer
        }
        .frame(minWidth: 700, idealWidth: 900, minHeight: 500, idealHeight: 700)
        .alert("Unsaved Changes", isPresented: $showDiscardAlert) {
            Button("Discard", role: .destructive) {
                state.closeEditor()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You have unsaved changes. Are you sure you want to discard them?")
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.title2)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text(state.editingItem?.name ?? "Editor")
                    .font(.headline)
                if let item = state.editingItem {
                    Text(item.displaySize)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if state.editorHasUnsavedChanges {
                Text("Modified")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.orange.opacity(0.2))
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Editor

    @ViewBuilder
    private var editorContent: some View {
        ZStack {
            if state.isEditorLoading {
                ProgressView("Downloading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextEditor(text: $state.editorText)
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            if let error = state.editorError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }

            Spacer()

            Button("Cancel") {
                if state.editorHasUnsavedChanges {
                    showDiscardAlert = true
                } else {
                    state.closeEditor()
                }
            }
            .keyboardShortcut(.cancelAction)

            Button {
                Task { await state.saveEditedItem() }
            } label: {
                if state.isEditorSaving {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text("Save")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!state.editorHasUnsavedChanges || state.isEditorSaving)
            .keyboardShortcut("s", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}
