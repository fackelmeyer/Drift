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
    @State private var passphrase: String = ""
    @State private var initialDirectory: String = ""

    @State private var isParsing = false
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
                    guard !isParsing else { return }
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
                    Button("Browse…") {
                        chooseKeyFile()
                    }
                }
                SecureField("Passphrase (optional)", text: $passphrase)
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
                .disabled(host.isEmpty || username.isEmpty || isTesting)

                if isTesting {
                    ProgressView()
                        .controlSize(.small)
                }

                Spacer()

                if let result = testResult {
                    Label(result, systemImage: testSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(testSuccess ? .green : .red)
                        .font(.caption)
                }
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
                .disabled(name.isEmpty || host.isEmpty || username.isEmpty)
        }
        .padding()
    }

    // MARK: - Helpers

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

        // Apply parsed values — guard against re-entrancy from onChange
        isParsing = true
        defer { isParsing = false }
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
        // Load credential from keychain
        if let secret = try? KeychainService.loadSecretKey(for: conn.id, serviceType: .sftp) {
            if conn.authMethod == .password {
                password = secret
            } else {
                passphrase = secret
            }
        }
    }

    private func saveConnection() {
        let conn = SFTPConnection(
            id: existingConnection?.id ?? UUID(),
            name: name,
            host: host,
            port: port,
            username: username,
            authMethod: authMethod,
            initialDirectory: initialDirectory.isEmpty ? nil : initialDirectory,
            privateKeyPath: authMethod == .privateKey ? (privateKeyPath.isEmpty ? nil : privateKeyPath) : nil
        )

        // Save credential to keychain
        let credential = authMethod == .password ? password : passphrase
        if !credential.isEmpty {
            do {
                try KeychainService.saveSecretKey(credential, for: conn.id, serviceType: .sftp)
            } catch {
                // Keychain save failed — user should still be able to save the connection
                // but they'll need to re-enter credentials on next connect
            }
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

        let sftpService = SFTPService(connection: SFTPConnection(
            name: name, host: host, port: port, username: username,
            authMethod: authMethod,
            initialDirectory: initialDirectory.isEmpty ? nil : initialDirectory,
            privateKeyPath: authMethod == .privateKey ? privateKeyPath : nil
        ))

        do {
            if authMethod == .privateKey, !privateKeyPath.isEmpty {
                let keyData = try Data(contentsOf: URL(fileURLWithPath: privateKeyPath))
                try await sftpService.connect(privateKeyData: keyData, passphrase: passphrase.isEmpty ? nil : passphrase)
            } else {
                try await sftpService.connect(password: password)
            }
            // Try listing to verify connection works
            _ = try await sftpService.listItems(container: "/", path: initialDirectory.isEmpty ? "/" : initialDirectory)
            try await sftpService.shutdown()
            testSuccess = true
            testResult = "Connected successfully"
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
            privateKeyPath = url.path
        }
    }
}
