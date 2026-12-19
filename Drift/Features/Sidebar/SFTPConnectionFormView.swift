//
//  SFTPConnectionFormView.swift
//  Drift
//
//  Created by Jonas Fackelmeyer on 20.04.26.
//

import SwiftUI

struct SFTPConnectionFormView: View {
    var connectionStore: ConnectionStore
    var existingConnection: SFTPConnection?
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var host: String = ""
    @State private var port: Int = 22
    @State private var username: String = ""
    @State private var authMethod: SFTPAuthMethod = .password
    @State private var password: String = ""
    @State private var privateKeyPath: String = ""
    @State private var privateKeyBookmark: Data?
    @State private var bookmarkedKeyPath: String?
    @State private var passphrase: String = ""
    @State private var saveError: String?
    @State private var initialDirectory: String = ""

    @State private var isTesting = false
    @State private var testResult: String?
    @State private var testSuccess = false

    private var isEditing: Bool { existingConnection != nil }

    var body: some View {
        VStack(spacing: 0) {
            formHeader
            Divider()
            formContent
            Divider()
            formActions
        }
        .frame(width: 480)
        .onAppear { loadExisting() }
    }

    // MARK: - Header

    private var formHeader: some View {
        Text(isEditing ? "Edit SFTP Connection" : "New SFTP Connection")
            .font(.headline)
            .padding()
    }

    // MARK: - Form Content

    private var formContent: some View {
        Form {
            connectionSection
            authenticationSection
            optionsSection
            testSection
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private var connectionSection: some View {
        Section("Connection") {
            TextField("Name", text: $name, prompt: Text("My Server"))

            TextField("Host", text: $host, prompt: Text("example.com"))
                .onChange(of: host) { _, newValue in
                    parseHostInput(newValue)
                }

            HStack {
                Text("Port")
                Spacer()
                TextField("Port", text: portBinding)
                    .frame(width: 80)
                    .multilineTextAlignment(.trailing)
                Stepper("", value: $port, in: 1...65535)
                    .labelsHidden()
            }

            TextField("Username", text: $username, prompt: Text("user"))
        }
    }

    @ViewBuilder
    private var authenticationSection: some View {
        Section("Authentication") {
            Picker("Method", selection: $authMethod) {
                ForEach(SFTPAuthMethod.allCases) { method in
                    Text(method.rawValue).tag(method)
                }
            }
            .pickerStyle(.segmented)

            if authMethod == .password {
                SecureField("Password", text: $password)
            } else {
                HStack {
                    TextField("Private Key Path", text: $privateKeyPath)
                        .truncationMode(.middle)
                        .onChange(of: privateKeyPath) { _, newValue in
                            // A typed path has no sandbox permission; only a picked file does.
                            if newValue != bookmarkedKeyPath {
                                privateKeyBookmark = nil
                            }
                        }
                    Button("Browse…") {
                        chooseKeyFile()
                    }
                }
                SecureField("Passphrase (optional)", text: $passphrase)
                Text("Supported: OpenSSH Ed25519 and RSA keys (with or without passphrase), unencrypted PEM EC keys.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var optionsSection: some View {
        Section("Options") {
            TextField("Initial Directory", text: $initialDirectory, prompt: Text("/home/user"))
        }
    }

    @ViewBuilder
    private var testSection: some View {
        Section {
            HStack {
                Button("Test Connection") {
                    Task { await testConnection() }
                }
                .disabled(!isFormValid || isTesting)

                if isTesting {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()
            }
            if let result = testResult {
                Label(result, systemImage: testSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(testSuccess ? .green : .red)
                    .font(.caption)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
            }
        }
    }

    // MARK: - Actions

    private var formActions: some View {
        HStack {
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button(isEditing ? "Save" : "Add") { saveConnection() }
                .keyboardShortcut(.defaultAction)
                .disabled(!isFormValid)
        }
        .padding()
    }

    // MARK: - Helpers

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var isFormValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !trimmedHost.isEmpty
            && !username.isEmpty
            && (authMethod == .password || !privateKeyPath.isEmpty)
    }

    private var portBinding: Binding<String> {
        Binding(
            get: { "\(port)" },
            set: { newValue in
                if let parsed = Int(newValue), (1...65535).contains(parsed) {
                    port = parsed
                }
            }
        )
    }

    /// Parses sftp://user@host:port URIs and user@host:port connection strings
    private func parseHostInput(_ input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)

        // Only parse if it looks like a URI or connection string
        guard trimmed.contains("@") || trimmed.contains("://") else { return }

        var working = trimmed

        // Strip protocol prefix
        for prefix in ["sftp://", "ssh://", "ftp://"] {
            if working.lowercased().hasPrefix(prefix) {
                working = String(working.dropFirst(prefix.count))
                break
            }
        }

        var parsedUser: String?
        var parsedHost: String
        var parsedPort: Int?

        // Extract user@host
        if let atIndex = working.lastIndex(of: "@") {
            parsedUser = String(working[working.startIndex..<atIndex])
            parsedHost = String(working[working.index(after: atIndex)...])
        } else {
            parsedHost = working
        }

        // Extract host:port
        if let colonIndex = parsedHost.lastIndex(of: ":") {
            let portStr = String(parsedHost[parsedHost.index(after: colonIndex)...])
            if let p = Int(portStr), (1...65535).contains(p) {
                parsedPort = p
                parsedHost = String(parsedHost[parsedHost.startIndex..<colonIndex])
            }
        }

        // Strip trailing slashes
        while parsedHost.hasSuffix("/") {
            parsedHost = String(parsedHost.dropLast())
        }

        guard !parsedHost.isEmpty else { return }

        // Apply parsed values
        host = parsedHost
        if let user = parsedUser, !user.isEmpty {
            username = user
        }
        if let p = parsedPort {
            port = p
        }
    }

    // MARK: - Logic

    private func loadExisting() {
        guard let conn = existingConnection else { return }
        name = conn.name
        host = conn.host
        port = conn.port
        username = conn.username
        authMethod = conn.authMethod
        initialDirectory = conn.initialDirectory ?? ""
        privateKeyPath = conn.privateKeyPath ?? ""
        privateKeyBookmark = conn.privateKeyBookmark
        bookmarkedKeyPath = conn.privateKeyBookmark == nil ? nil : conn.privateKeyPath
        // Load credential from keychain
        if let secret = try? KeychainService.loadSecretKey(for: conn.id, serviceType: .sftp) {
            if conn.authMethod == .password {
                password = secret
            } else {
                passphrase = secret
            }
        }
    }

    private func makeConnection(id: UUID) -> SFTPConnection {
        let directory = initialDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesKey = authMethod == .privateKey
        return SFTPConnection(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            host: trimmedHost,
            port: port,
            username: username,
            authMethod: authMethod,
            initialDirectory: directory.isEmpty ? nil : directory,
            privateKeyPath: usesKey && !privateKeyPath.isEmpty ? privateKeyPath : nil,
            privateKeyBookmark: usesKey ? privateKeyBookmark : nil
        )
    }

    private func saveConnection() {
        let conn = makeConnection(id: existingConnection?.id ?? UUID())

        // The keychain holds the password or the key passphrase. An empty value removes a stale
        // one, so a former password is never sent as a key passphrase after switching methods.
        let credential = authMethod == .password ? password : passphrase
        do {
            if credential.isEmpty {
                try KeychainService.deleteSecretKey(for: conn.id, serviceType: .sftp)
            } else {
                try KeychainService.saveSecretKey(credential, for: conn.id, serviceType: .sftp)
            }
        } catch {
            saveError = "Could not store credentials in the keychain: \(error.localizedDescription)"
            return
        }

        if isEditing {
            connectionStore.updateSFTP(conn)
        } else {
            connectionStore.addSFTP(conn)
        }
        dismiss()
    }

    private func testConnection() async {
        isTesting = true
        testResult = nil

        let connection = makeConnection(id: UUID())
        let sftpService = SFTPService(connection: connection)

        do {
            let authentication: SFTPAuthentication = authMethod == .privateKey
                ? .privateKey(try connection.readPrivateKey(), passphrase: passphrase.isEmpty ? nil : passphrase)
                : .password(password)
            try await sftpService.connect(authentication)
            // Try listing to verify connection works
            _ = try await sftpService.listItems(container: "/", path: connection.initialDirectory ?? "/")
            let outcome = await sftpService.hostKeyOutcome
            try await sftpService.shutdown()
            testSuccess = true
            if case let .trustedNewHost(fingerprint) = outcome {
                testResult = "Connected. New host key trusted: \(fingerprint)"
            } else {
                testResult = "Connected successfully"
            }
        } catch {
            testSuccess = false
            testResult = SFTPService.describeError(error)
            try? await sftpService.shutdown()
        }

        isTesting = false
    }

    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Select Key"
        panel.message = "Choose your SSH private key file"

        // Start in ~/.ssh if it exists
        let sshDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if FileManager.default.fileExists(atPath: sshDir.path) {
            panel.directoryURL = sshDir
        }

        if panel.runModal() == .OK, let url = panel.url {
            privateKeyBookmark = try? url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            bookmarkedKeyPath = url.path
            privateKeyPath = url.path
        }
    }
}
