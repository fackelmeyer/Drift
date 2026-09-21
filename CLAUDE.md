# Drift — Project Instructions for Claude Code

## Project Overview

Drift is a native macOS S3 & SFTP client built with Swift 6 and SwiftUI, targeting macOS 26 (Tahoe). It uses Soto for AWS S3 operations and TCA (The Composable Architecture) for the transfer engine.

## Tech Stack

- **Language**: Swift 6 (`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, `SWIFT_APPROACHABLE_CONCURRENCY = YES`)
- **UI**: SwiftUI (macOS 26+, Liquid Glass design)
- **S3 Backend**: Soto v7.13.0 (`SotoS3`, `SotoCore`, `SotoS3FileTransfer`)
- **State Management**: `@Observable` classes for UI state, TCA `Reducer` for transfers
- **Package Manager**: Swift Package Manager (Xcode-managed)

## Build & Run

- Build: Use `BuildProject` MCP command (Xcode build system)
- Quick validation: Use `XcodeRefreshCodeIssuesInFile` for fast per-file diagnostics
- Tests: `RunAllTests` MCP command

## Project Structure

```
Drift/
  Drift/
    DriftApp.swift              # @main entry point, WindowGroup + Settings
    Views/MainWindow.swift      # NavigationSplitView (sidebar | browser | detail)
    Models/
      Connection.swift          # S3Connection, S3Provider, ConnectionStore
      RemoteItem.swift          # File/folder/bucket model
      TransferItem.swift        # Transfer queue item
      TransferLogEntry.swift    # Transfer history entry
      Bookmark.swift            # Location bookmark model
      TransferGroup.swift       # Multi-file download batch (+ DownloadRequest, ArchiveTarget)
      AppSettings.swift         # UserDefaults-backed settings
    Services/
      S3Service.swift           # All S3 operations (Soto wrapper)
      KeychainService.swift     # Secure credential storage
      BookmarkStore.swift       # Bookmark persistence (JSON)
      TransferLogStore.swift    # Transfer history persistence
    Features/
      Browser/
        BrowserState.swift      # @Observable browser state + methods
        BrowserView.swift       # File table, context menus, dialogs (split into multiple structs)
        DownloadCoordinator.swift # Selection → destination picker → recursive plan → transfer queue (folder or ZIP)
      Detail/
        DetailView.swift        # File metadata, tags, versions, preview
        VersionListView.swift   # S3 object version history
      Editor/
        TextEditorSheet.swift   # Inline text file editor (download-edit-upload)
      Sidebar/
        SidebarView.swift       # Connection list, bookmarks
        ConnectionFormView.swift # Add/edit connection form
      Sync/
        SyncView.swift          # Bidirectional S3 sync
      Transfers/
        TransferFeature.swift   # TCA Reducer for transfer queue
        TransferListView.swift  # Transfer panel UI
    Utilities/
      FileSize.swift            # Byte formatting helper
      ZipArchiver.swift         # Sandbox-safe ZIP via NSFileCoordinator(.forUploading)
```

## Architecture Patterns

- **`@Observable` + `@Bindable`**: Use `@Observable final class` for UI state. Mark with `@MainActor`. Use `@Bindable var` in views that need `$bindings`.
- **TCA for transfers only**: `TransferFeature` is a `nonisolated struct: Reducer, Sendable`. Uses `.cancellable(id:)` / `.cancel(id:)` for pause/resume.
- **No Combine**: Use Swift async/await instead. Avoid `import Combine`.
- **S3ServiceRegistry**: Singleton `@MainActor` registry mapping `UUID → S3Service`. Transfer reducer looks up services by connection ID.
- **Multi-file downloads**: `DownloadCoordinator` expands folders via `RemoteFileService.listAllFiles`, mirrors the remote tree locally, and queues everything as one `TransferGroup` (`.queueDownloadBatch`). ZIP downloads stage into a temp folder and the reducer zips it once every member is terminal. Desktop clients (Transmit, Cyberduck) never zip; ZIP is offered as a secondary option only.

## Code Style

- **Naming**: PascalCase for types, camelCase for properties/methods
- **MARK comments**: Use `// MARK: -` to separate logical sections
- **Concurrency**: All `@Observable` classes default to `@MainActor`. Use `nonisolated` only for TCA reducers.
- **Error handling**: Use `S3ServiceError.describe(_:)` to extract human-readable messages from Soto errors
- **File header**: Standard Xcode header comment (file, project, author, date)

## IMPORTANT: SwiftUI Type-Checker Workaround

When a SwiftUI `body` grows beyond ~100 lines, the Swift compiler may fail with "unable to type-check this expression in reasonable time". **Split into separate struct types** — each struct gets its own type-checking budget.

Current pattern in `BrowserView.swift`:
- `BrowserView` — lean body, delegates to sub-views
- `BrowserDialogsModifier` — `ViewModifier` bundling all sheets/alerts/overlays
- `FileTableView`, `FileContextMenu`, `BreadcrumbBar` — separate structs
- `PresignedURLSheet`, `BrowserEmptyView`, `BrowserErrorView` — separate structs

**ALWAYS follow this pattern when adding new UI complexity.**

## Soto-Specific Notes

- `s3.signURL(url:httpMethod:expires:)` requires a manually constructed `URL` + `NIOCore.TimeAmount`
- Soto has no `s3.url(forBucket:key:)` convenience — construct URLs manually
- Path-style URLs for custom endpoints, virtual-hosted for AWS
- `SotoS3FileTransfer.S3FileTransferManager.sync()` for bidirectional sync

## S3 Providers Supported

AWS, Cloudflare R2, MinIO, Hetzner, Wasabi, Backblaze B2, Custom endpoints

## Entitlements

- App Sandbox enabled
- Network client access (outbound connections)
- User-selected file read-write access
