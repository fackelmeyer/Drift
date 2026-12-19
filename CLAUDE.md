# Drift — Project Instructions for Claude Code

## Project Overview

Drift is a native macOS S3 & SFTP client built with Swift 6 and SwiftUI, targeting macOS 26 (Tahoe). It uses Soto for S3 and Citadel for SFTP; the transfer engine is a plain `@Observable` queue (no TCA).

## Tech Stack

- **Language**: Swift 6 language mode (`SWIFT_VERSION = 6.0`, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, `SWIFT_APPROACHABLE_CONCURRENCY = YES`)
- **UI**: SwiftUI (macOS 26+, Liquid Glass design)
- **S3 Backend**: Soto v7.13.0 (`SotoS3`, `SotoCore`, `SotoS3FileTransfer`)
- **State Management**: `@Observable` classes everywhere, including the transfer engine (`TransferQueue`)
- **Package Manager**: Swift Package Manager (Xcode-managed)

## Build & Run

- Build: Use `BuildProject` MCP command (Xcode build system)
- Quick validation: Use `XcodeRefreshCodeIssuesInFile` for fast per-file diagnostics
- Tests: `RunAllTests` MCP command
- CLI fallback: `xcodebuild -scheme Drift -destination 'platform=macOS' CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO test -only-testing:DriftTests` (unsigned test runs are not sandboxed)
- SFTP integration tests (`SFTPIntegrationTests`) run only when `TEST_RUNNER_DRIFT_SFTP_*` variables point at a test server; see the file header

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
      S3Service.swift           # All S3 operations (Soto wrapper) + ServiceRegistry
      SFTPService.swift         # SFTP operations (Citadel), pipelined up/downloads (64 requests in flight)
      RemoteFileService.swift   # Protocol shared by S3Service and SFTPService
      KnownHostsStore.swift     # Trust-on-first-use SSH host keys (known_hosts.json)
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
        TransferQueue.swift     # @Observable transfer engine: limits, pause/resume, retries, groups
        TransferClient.swift    # Injectable transfer dependency (live + test values)
        TransferListView.swift  # Transfer panel UI
    Utilities/
      FileSize.swift            # Byte formatting helper
      ZipArchiver.swift         # Sandbox-safe ZIP via NSFileCoordinator(.forUploading)
      RemotePath.swift          # Path/key helpers: safe local names, S3 key encoding, copy source
      AppPaths.swift            # App Support / temp directories, log subsystem
```

## Architecture Patterns

- **`@Observable` + `@Bindable`**: Use `@Observable final class` for UI state. Mark with `@MainActor`. Use `@Bindable var` in views that need `$bindings`.
- **Transfer engine**: `TransferQueue` is a `@MainActor @Observable` class. Each running transfer carries a run token; results from a paused, cancelled or restarted run are dropped. Retries back off exponentially (`notBefore`).
- **No Combine**: Use Swift async/await instead. Avoid `import Combine`.
- **ServiceRegistry**: Singleton `@MainActor` registry mapping `UUID → any RemoteFileService`. Services of other connections stay registered so running transfers survive a connection switch; `shutdown(connectionID:)` on disconnect/delete.
- **TransferClient**: `TransferQueue` never touches services directly; all side effects go through the injected `TransferClient` (closures are `@concurrent`, so I/O never runs on the main actor). Tests inject fakes plus `sleep`/`now`.
- **SFTP host keys**: Trust on first use via `KnownHostsStore`; a changed key fails with `SFTPServiceError.hostKeyMismatch` until the user picks "Reset Host Key".
- **Multi-file downloads**: `DownloadCoordinator` expands folders via `RemoteFileService.listAllFiles`, mirrors the remote tree locally, and queues everything as one `TransferGroup` (`.queueDownloadBatch`). ZIP downloads stage into a temp folder and the queue zips it once every member is terminal (Apple's ZIP writes ZIP64 above 4 GB). Desktop clients (Transmit, Cyberduck) never zip; ZIP is offered as a secondary option only.

## Code Style

- **Naming**: PascalCase for types, camelCase for properties/methods
- **MARK comments**: Use `// MARK: -` to separate logical sections
- **Concurrency**: All `@Observable` classes default to `@MainActor`. Heavy work (transfers, folder scans, ZIP) goes into `@concurrent` functions.
- **Error handling**: Use `ServiceRegistry.describe(_:for:)` (dispatches to `S3ServiceError.describe` / `SFTPService.describeError`) for human-readable messages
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
