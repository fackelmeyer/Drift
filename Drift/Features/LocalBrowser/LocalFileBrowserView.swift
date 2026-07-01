//
//  LocalFileBrowserView.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import SwiftUI

struct LocalFileBrowserView: View {
    @Bindable var state: LocalBrowserState

    var body: some View {
        VStack(spacing: 0) {
            if state.currentDirectory != nil {
                LocalBreadcrumbBar(state: state)
                Divider()
                localFileContent
            } else {
                LocalBrowserPlaceholder {
                    state.chooseRootFolder()
                }
            }
        }
    }

    @ViewBuilder
    private var localFileContent: some View {
        if state.isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = state.error {
            LocalBrowserErrorView(error: error) {
                state.refresh()
            }
        } else if state.items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("Empty Folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            LocalFileListView(state: state)
        }
    }
}

// MARK: - Placeholder

struct LocalBrowserPlaceholder: View {
    let onChooseFolder: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder.badge.plus")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("No Local Folder")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Choose Folder…", action: onChooseFolder)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Breadcrumb Bar

struct LocalBreadcrumbBar: View {
    @Bindable var state: LocalBrowserState

    var body: some View {
        HStack(spacing: 3) {
            Button {
                state.chooseRootFolder()
            } label: {
                Image(systemName: "internaldrive")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .help("Change folder")

            // Show only last 2 components to save space
            let visible = Array(state.pathComponents.suffix(3))
            let startIndex = state.pathComponents.count - visible.count

            if startIndex > 0 {
                Image(systemName: "chevron.right")
                    .font(.system(size: 7))
                    .foregroundStyle(.tertiary)
                Text("…")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            ForEach(Array(visible.enumerated()), id: \.offset) { offset, component in
                Image(systemName: "chevron.right")
                    .font(.system(size: 7))
                    .foregroundStyle(.tertiary)

                let realIndex = startIndex + offset
                Button(component) {
                    state.navigateToPathComponent(at: realIndex)
                }
                .buttonStyle(.plain)
                .font(.caption2)
                .fontWeight(offset == visible.count - 1 ? .semibold : .regular)
                .lineLimit(1)
            }

            Spacer()

            Button {
                state.navigateUp()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
            .disabled(state.pathComponents.count <= 1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.bar)
    }
}

// MARK: - File List

struct LocalFileListView: View {
    @Bindable var state: LocalBrowserState

    var body: some View {
        List(state.sortedItems) { item in
            LocalFileRow(item: item)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if item.isDirectory {
                        state.navigateToFolder(item)
                    } else {
                        NSWorkspace.shared.open(item.url)
                    }
                }
                .contextMenu {
                    if item.isDirectory {
                        Button("Open") { state.navigateToFolder(item) }
                    }
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([item.url])
                    }
                }
        }
        .listStyle(.plain)
    }
}

// MARK: - File Row

struct LocalFileRow: View {
    let item: LocalItem

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: item.iconName)
                .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)
                .frame(width: 14)
                .font(.caption)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                    .lineLimit(1)
                    .font(.callout)
                if !item.isDirectory {
                    Text(item.displaySize)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 1)
    }
}

// MARK: - Error View

struct LocalBrowserErrorView: View {
    let error: String
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title2)
                .foregroundStyle(.orange)
            Text(error)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Retry", action: onRetry)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
