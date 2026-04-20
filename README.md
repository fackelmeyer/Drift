# Drift

A native macOS client for Amazon S3 and S3-compatible storage providers. Built with Swift 6, SwiftUI, and the Liquid Glass design language for macOS 26 (Tahoe).

## Features

### Storage Management
- **Multi-provider support** — AWS S3, Cloudflare R2, MinIO, Hetzner, Wasabi, Backblaze B2, and custom S3-compatible endpoints
- **Bucket browsing** — Navigate buckets, folders, and files with breadcrumb navigation
- **File operations** — Upload, download, rename, copy, move, and delete (including recursive folder delete)
- **Drag & Drop** — Drop files to upload, drag files out to download
- **New folders** — Create folders directly from the toolbar

### Transfer Engine
- **Queued transfers** — Upload and download queue with configurable concurrency (1–8 simultaneous)
- **Pause / Resume / Cancel** — Full control over individual transfers
- **Progress tracking** — Real-time byte-level progress with transfer panel overlay
- **Transfer history** — Persistent log of completed transfers

### File Editing & Preview
- **Inline text editor** — Edit text files (code, config, JSON, YAML, etc.) directly in-app with monospace editor, dirty tracking, and Cmd+S save
- **QuickLook preview** — Preview images, PDFs, videos, and text files without downloading
- **Presigned URLs** — Generate time-limited shareable links with configurable expiration

### Advanced S3 Features
- **Object versioning** — Browse version history, restore previous versions, delete specific versions
- **Object tagging** — View and edit S3 object tags (key-value metadata)
- **Bidirectional sync** — Sync local folders with S3 prefixes (upload, download, or mirror)
- **Bookmarks** — Save frequently accessed paths for quick navigation

### Security
- **Keychain storage** — Credentials stored securely in macOS Keychain
- **App Sandbox** — Runs sandboxed with minimal entitlements
- **No telemetry** — Zero tracking, zero analytics, fully offline-capable

## Requirements

| Requirement | Version |
|---|---|
| macOS | 26.0+ (Tahoe) |
| Xcode | 26.0+ |
| Swift | 6.0+ |

## Getting Started

1. **Clone the repository**
   ```bash
   git clone https://github.com/your-username/Drift.git
   cd Drift
   ```

2. **Open in Xcode**
   ```bash
   open Drift.xcodeproj
   ```

3. **Build & Run**

   Xcode will automatically resolve Swift Package Manager dependencies on first open. Select the `Drift` scheme and press Cmd+R.

4. **Add a connection**

   Click the `+` button in the sidebar to add an S3 connection. Choose a provider preset or enter custom endpoint details.

## Architecture

```
┌─────────────────────────────────────────────────┐
│                   DriftApp                       │
│              (@main, WindowGroup)                │
├──────────┬──────────────────┬───────────────────┤
│ Sidebar  │     Browser      │      Detail       │
│          │                  │                   │
│ Connections │  File Table    │  Metadata         │
│ Bookmarks   │  Context Menus │  Tags / Versions  │
│             │  Breadcrumbs   │  Preview          │
├─────────────┴────────────────┴───────────────────┤
│                 Transfer Panel                    │
│           (TCA Reducer — queued transfers)        │
├──────────────────────────────────────────────────┤
│              Services Layer                       │
│  S3Service · KeychainService · BookmarkStore      │
└──────────────────────────────────────────────────┘
```

**State management** uses two patterns:
- `@Observable` classes (`BrowserState`, `ConnectionStore`) for UI-driven state
- TCA `Reducer` (`TransferFeature`) for the transfer queue — supports cancellation, pause/resume, and concurrent transfer limits

## Dependencies

| Package | Version | Purpose |
|---|---|---|
| [Soto](https://github.com/soto-project/soto) | 7.13.0+ | AWS S3 SDK (SotoS3, SotoCore) |
| [Soto S3 File Transfer](https://github.com/soto-project/soto-s3-file-transfer) | 2.3.0+ | Managed file transfers & sync |
| [Swift Composable Architecture](https://github.com/pointfreeco/swift-composable-architecture) | 1.25.5+ | Transfer queue state management |

All dependencies are managed via Swift Package Manager and resolve automatically in Xcode.

## Project Structure

```
Drift/
├── DriftApp.swift                 # App entry point
├── Views/MainWindow.swift         # Three-column NavigationSplitView
├── Models/                        # Data models & stores
├── Services/                      # S3, Keychain, persistence
├── Features/
│   ├── Browser/                   # File browsing, context menus
│   ├── Detail/                    # Metadata, tags, versions
│   ├── Editor/                    # Inline text editor
│   ├── Sidebar/                   # Connections, bookmarks
│   ├── Sync/                      # S3 bidirectional sync
│   └── Transfers/                 # TCA-based transfer engine
└── Utilities/                     # Helpers (file size formatting)
```

## Supported S3 Providers

| Provider | Path Style | Default Region |
|---|---|---|
| Amazon S3 | Virtual-hosted | us-east-1 |
| Cloudflare R2 | Path | auto |
| MinIO | Path | us-east-1 |
| Hetzner Object Storage | Path | fsn1 |
| Wasabi | Path | us-east-1 |
| Backblaze B2 | Path | us-west-004 |
| Custom | Configurable | Configurable |

## License

This project is proprietary. All rights reserved.
