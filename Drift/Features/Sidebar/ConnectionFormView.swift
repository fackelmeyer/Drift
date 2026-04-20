import SwiftUI

struct ConnectionFormView: View {
    @Environment(\.dismiss) private var dismiss
    var connectionStore: ConnectionStore

    @State private var name: String
    @State private var provider: S3Provider
    @State private var endpoint: String
    @State private var region: String
    @State private var accessKeyID: String
    @State private var secretAccessKey: String
    @State private var forcePathStyle: Bool
    @State private var defaultBucket: String
    @State private var isTesting: Bool = false
    @State private var testResult: TestResult?

    private let existingConnection: S3Connection?

    enum TestResult {
        case success(bucketCount: Int)
        case failure(String)
    }

    init(connectionStore: ConnectionStore, existingConnection: S3Connection? = nil) {
        self.connectionStore = connectionStore
        self.existingConnection = existingConnection
        _name = State(initialValue: existingConnection?.name ?? "")
        _provider = State(initialValue: existingConnection?.provider ?? .custom)
        _endpoint = State(initialValue: existingConnection?.endpoint ?? "")
        _region = State(initialValue: existingConnection?.region ?? "us-east-1")
        _accessKeyID = State(initialValue: existingConnection?.accessKeyID ?? "")
        _secretAccessKey = State(initialValue: "")
        _forcePathStyle = State(initialValue: existingConnection?.forcePathStyle ?? false)
        _defaultBucket = State(initialValue: existingConnection?.defaultBucket ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(existingConnection == nil ? "New S3 Connection" : "Edit Connection")
                    .font(.headline)
                Spacer()
            }
            .padding()

            Divider()

            // Form
            Form {
                Section("Provider") {
                    Picker("Provider", selection: $provider) {
                        ForEach(S3Provider.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    .onChange(of: provider) { _, newProvider in
                        if newProvider != .custom {
                            endpoint = newProvider.defaultEndpoint
                            region = newProvider.defaultRegion
                            forcePathStyle = newProvider.requiresForcePathStyle
                        }
                    }
                }

                Section("Connection") {
                    TextField("Connection Name", text: $name)
                    TextField("Endpoint URL", text: $endpoint)
                        .textContentType(.URL)
                    TextField("Region", text: $region)
                    Toggle("Force Path Style", isOn: $forcePathStyle)
                    TextField("Default Bucket (optional)", text: $defaultBucket)
                }

                Section("Credentials") {
                    TextField("Access Key ID", text: $accessKeyID)
                    SecureField("Secret Access Key", text: $secretAccessKey)

                    if existingConnection != nil && secretAccessKey.isEmpty {
                        Text("Leave empty to keep existing secret")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                // Test Result
                if let result = testResult {
                    Section {
                        switch result {
                        case .success(let count):
                            Label("Connected successfully — \(count) bucket(s) found", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        case .failure(let error):
                            Label(error, systemImage: "xmark.circle.fill")
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            // Actions
            HStack {
                Button("Test Connection") {
                    testConnection()
                }
                .disabled(isTesting || accessKeyID.isEmpty || (secretAccessKey.isEmpty && existingConnection == nil))

                if isTesting {
                    ProgressView()
                        .scaleEffect(0.7)
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Save") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || accessKeyID.isEmpty || (secretAccessKey.isEmpty && existingConnection == nil))
            }
            .padding()
        }
        .frame(width: 480, height: 560)
    }

    private func save() {
        let id = existingConnection?.id ?? UUID()

        // Save secret to Keychain
        if !secretAccessKey.isEmpty {
            do {
                try KeychainService.saveSecretKey(secretAccessKey, for: id)
            } catch {
                testResult = .failure("Failed to save credentials: \(error.localizedDescription)")
                return
            }
        }

        let connection = S3Connection(
            id: id,
            name: name,
            provider: provider,
            endpoint: endpoint,
            region: region,
            accessKeyID: accessKeyID,
            forcePathStyle: forcePathStyle,
            defaultBucket: defaultBucket.isEmpty ? nil : defaultBucket
        )

        if existingConnection != nil {
            connectionStore.updateS3(connection)
        } else {
            connectionStore.addS3(connection)
        }

        dismiss()
    }

    private func testConnection() {
        isTesting = true
        testResult = nil

        let secret: String
        if !secretAccessKey.isEmpty {
            secret = secretAccessKey
        } else if let existing = existingConnection {
            do {
                secret = try KeychainService.loadSecretKey(for: existing.id)
            } catch {
                testResult = .failure("Cannot load stored credentials")
                isTesting = false
                return
            }
        } else {
            testResult = .failure("No secret key provided")
            isTesting = false
            return
        }

        let conn = S3Connection(
            name: name,
            provider: provider,
            endpoint: endpoint,
            region: region,
            accessKeyID: accessKeyID,
            forcePathStyle: forcePathStyle
        )

        Task {
            let service = S3Service(connection: conn, secretAccessKey: secret)
            do {
                let buckets = try await service.listBuckets()
                await MainActor.run {
                    testResult = .success(bucketCount: buckets.count)
                    isTesting = false
                }
            } catch {
                await MainActor.run {
                    testResult = .failure(S3ServiceError.describe(error))
                    isTesting = false
                }
            }
            try? await service.shutdown()
        }
    }
}
