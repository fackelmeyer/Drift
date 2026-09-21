import SwiftUI
import ComposableArchitecture

struct TransferListView: View {
    let store: StoreOf<TransferFeature>
    @State private var selectedTab: TransferTab = .active

    enum TransferTab: String, CaseIterable {
        case active = "Active"
        case history = "History"
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Label("Transfers", systemImage: "arrow.up.arrow.down")
                    .font(.headline)

                Picker("", selection: $selectedTab) {
                    ForEach(TransferTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 160)

                Spacer()

                if selectedTab == .active && store.completedCount > 0 {
                    Button("Clear Completed") {
                        store.send(.clearCompleted)
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                if selectedTab == .history && !TransferLogStore.shared.entries.isEmpty {
                    Button("Clear History") {
                        TransferLogStore.shared.clear()
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Button {
                    store.send(.toggleTransferPanel)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            // Content
            switch selectedTab {
            case .active:
                activeTransfersList
            case .history:
                historyList
            }
        }
    }

    // MARK: - Active Transfers

    @ViewBuilder
    private var activeTransfersList: some View {
        if store.transfers.isEmpty {
            Text("No transfers")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(store.groups) { group in
                    TransferGroupRowView(
                        group: group,
                        members: store.transfers.filter { $0.groupID == group.id },
                        onCancel: { store.send(.cancelGroup(id: group.id)) },
                        onRetry: { store.send(.retryGroup(id: group.id)) }
                    )
                }
                ForEach(store.ungroupedTransfers) { transfer in
                    transferRow(transfer)
                }
            }
            .listStyle(.plain)
        }
    }

    private func transferRow(_ transfer: TransferItem) -> some View {
        TransferRowView(transfer: transfer) { action in
            switch action {
            case .pause:
                store.send(.pause(id: transfer.id))
            case .resume:
                store.send(.resume(id: transfer.id))
            case .cancel:
                store.send(.cancel(id: transfer.id))
            case .retry:
                store.send(.retry(id: transfer.id))
            }
        }
    }

    // MARK: - History

    @ViewBuilder
    private var historyList: some View {
        let entries = TransferLogStore.shared.entries
        if entries.isEmpty {
            Text("No transfer history")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(entries) { entry in
                    HStack(spacing: 10) {
                        Image(systemName: entry.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                            .foregroundStyle(entry.status == .completed ? .green : .red)
                            .font(.title3)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.fileName)
                                .font(.callout)
                                .fontWeight(.medium)
                                .lineLimit(1)

                            HStack(spacing: 8) {
                                Text(entry.container)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)

                                if let error = entry.error {
                                    Text(error)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                        .lineLimit(1)
                                }
                            }
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 2) {
                            Text(FileSize.formatted(bytes: entry.totalBytes))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()

                            Text(entry.completedAt, style: .relative)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.plain)
        }
    }
}

// MARK: - Group Row

/// One row per multi-file download: aggregate progress, then a "Show in Finder" shortcut.
struct TransferGroupRowView: View {
    let group: TransferGroup
    let members: [TransferItem]
    let onCancel: () -> Void
    let onRetry: () -> Void

    @State private var isExpanded = false

    private var completedCount: Int { members.filter { $0.status == .completed }.count }
    private var failedCount: Int { members.filter { $0.status == .failed }.count }

    private var transferredBytes: Int64 {
        members.reduce(0) { sum, item in
            item.status == .completed ? sum + item.totalBytes : sum + item.bytesTransferred
        }
    }

    private var progress: Double {
        guard group.totalBytes > 0 else {
            return group.fileCount > 0 ? Double(completedCount) / Double(group.fileCount) : 1
        }
        return min(1, Double(transferredBytes) / Double(group.totalBytes))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            headerRow
            if isExpanded {
                ForEach(members.filter { $0.status != .completed }) { item in
                    HStack(spacing: 6) {
                        Image(systemName: item.statusIcon)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(item.localURL.lastPathComponent)
                            .font(.caption)
                            .lineLimit(1)
                        if item.status == .active {
                            ProgressView(value: item.progress)
                                .frame(maxWidth: 120)
                        }
                        if let error = item.error, item.status == .failed {
                            Text(error)
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(.leading, 34)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(statusColor)
                .font(.title3)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 4) {
                Text(group.name)
                    .font(.callout)
                    .fontWeight(.medium)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    if group.status == .transferring || group.status == .archiving {
                        ProgressView(value: progress)
                            .frame(maxWidth: 200)
                    }
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(group.status.isFailed ? .red : .secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Text(FileSize.formatted(bytes: group.totalBytes))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            HStack(spacing: 4) {
                if !group.status.isTerminal && group.fileCount > 0 {
                    Button { isExpanded.toggle() } label: {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Show individual files")
                }

                if group.status == .completed {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([group.destination])
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .buttonStyle(.plain)
                    .help("Show in Finder")
                } else if group.status.isFailed && failedCount > 0 {
                    Button(action: onRetry) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.orange)
                    .help("Retry failed files")
                } else if group.status == .transferring {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var iconName: String {
        switch group.status {
        case .transferring: return group.isArchive ? "doc.zipper" : "folder.fill"
        case .archiving: return "doc.zipper"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    private var statusColor: Color {
        switch group.status {
        case .transferring, .archiving: return .accentColor
        case .completed: return .green
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch group.status {
        case .transferring:
            let percent = Int(progress * 100)
            return "\(completedCount) of \(group.fileCount) files — \(percent)%"
        case .archiving:
            return "Creating ZIP…"
        case .completed:
            return group.isArchive ? "ZIP saved" : "\(group.fileCount) files downloaded"
        case .failed(let message):
            return message
        }
    }
}

private extension TransferGroup.Status {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - Transfer Row

struct TransferRowView: View {
    let transfer: TransferItem
    let onAction: (TransferRowAction) -> Void

    enum TransferRowAction {
        case pause, resume, cancel, retry
    }

    var body: some View {
        HStack(spacing: 10) {
            // Direction icon
            Image(systemName: transfer.statusIcon)
                .foregroundStyle(statusColor)
                .font(.title3)
                .frame(width: 24)

            // File info
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(transfer.displayName)
                        .font(.callout)
                        .fontWeight(.medium)
                        .lineLimit(1)

                    if transfer.retryCount > 0 && !transfer.isTerminal {
                        Text("Attempt \(transfer.retryCount + 1)/\(transfer.maxRetries + 1)")
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.orange.opacity(0.2))
                            .clipShape(Capsule())
                    }
                }

                HStack(spacing: 8) {
                    if transfer.status == .active {
                        ProgressView(value: transfer.progress)
                            .frame(maxWidth: 200)
                    }

                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            // Size
            Text(FileSize.formatted(bytes: transfer.totalBytes))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            // Actions
            HStack(spacing: 4) {
                if transfer.status == .active {
                    Button { onAction(.pause) } label: {
                        Image(systemName: "pause.fill")
                    }
                    .buttonStyle(.plain)
                } else if transfer.status == .paused || transfer.status == .queued {
                    Button { onAction(.resume) } label: {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.plain)
                } else if transfer.status == .failed {
                    Button { onAction(.retry) } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.orange)
                }

                if !transfer.isTerminal {
                    Button { onAction(.cancel) } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch transfer.status {
        case .queued: return .secondary
        case .active: return .accentColor
        case .paused: return .orange
        case .completed: return .green
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch transfer.status {
        case .queued: return "Queued"
        case .active:
            let percent = Int(transfer.progress * 100)
            let transferred = FileSize.formatted(bytes: transfer.bytesTransferred)
            return "\(percent)% — \(transferred)"
        case .paused: return "Paused — restarts from 0%"
        case .completed: return "Completed"
        case .failed: return transfer.error ?? "Failed"
        }
    }
}
