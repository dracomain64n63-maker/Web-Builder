import SwiftUI
import PhotosUI
import UIKit

struct ContentView: View {
    @AppStorage("githubBuildRepository") private var githubRepository = "Website-To-IPA"
    @State private var appName = "GTA 6"
    @State private var websiteAddress = "https://grandtheftgta.com/"
    @State private var githubToken = ""
    @State private var photoSelection: PhotosPickerItem?
    @State private var selectedImage: UIImage?
    @State private var hasSavedToken = false
    @State private var isSavingToken = false
    @State private var isBuilding = false
    @State private var statusMessage = "Choose an icon, then start your build."
    @State private var errorMessage: String?
    @State private var buildURL: URL?
    @State private var downloadedIPA: URL?

    var body: some View {
        NavigationStack {
            Form {
                Section("App details") {
                    TextField("App name", text: $appName)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                    TextField("Website URL", text: $websiteAddress)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("App icon") {
                    HStack(spacing: 16) {
                        Group {
                            if let selectedImage {
                                Image(uiImage: selectedImage)
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                Image(systemName: "app.fill")
                                    .resizable()
                                    .scaledToFit()
                                    .padding(24)
                                    .foregroundStyle(.secondary)
                                    .background(Color(.secondarySystemBackground))
                            }
                        }
                        .frame(width: 84, height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: 18))

                        PhotosPicker(selection: $photoSelection, matching: .images) {
                            Label(selectedImage == nil ? "Choose Photo" : "Change Photo", systemImage: "photo")
                        }
                    }
                    Text("The icon is sent as a temporary build input. It is not committed to your repository.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("GitHub connection") {
                    TextField("GitHub repository name", text: $githubRepository)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Text("Use an existing public or private repository with a README/default branch, owned by the GitHub account connected with your token. The Builder automatically installs or updates build.yml and the website app template there.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    SecureField("Fine-grained GitHub token", text: $githubToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        saveToken()
                    } label: {
                        if isSavingToken {
                            ProgressView()
                        } else {
                            Label("Save Token Securely", systemImage: "lock.fill")
                        }
                    }
                    .disabled(githubToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSavingToken)
                    Label(hasSavedToken ? "GitHub token saved in Keychain" : "No GitHub token saved", systemImage: hasSavedToken ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(hasSavedToken ? .green : .secondary)
                    Text("For the selected repository, grant Metadata: Read-only, Contents: Read and write, Workflows: Read and write, and Actions: Read and write. The Builder needs these permissions to install the compiler, start the build, and retrieve the IPA.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Button {
                        startBuild()
                    } label: {
                        HStack {
                            Spacer()
                            if isBuilding {
                                ProgressView().tint(.white)
                                Text("Building IPA…")
                            } else {
                                Label("Build IPA", systemImage: "hammer.fill")
                            }
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isBuilding || selectedImage == nil || !hasSavedToken)

                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    if let downloadedIPA {
                        ShareLink(item: downloadedIPA) {
                            Label("Save / Share IPA", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if let buildURL {
                        Link(destination: buildURL) {
                            Label("Open Build Logs", systemImage: "arrow.up.right.square")
                        }
                    }
                }
            }
            .navigationTitle("Website IPA Builder")
            .onChange(of: photoSelection) { newItem in
                guard let newItem else { return }
                Task { await loadPhoto(from: newItem) }
            }
            .task {
                do {
                    hasSavedToken = try KeychainStore.loadToken() != nil
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            .alert("Builder", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "An unknown error occurred.")
            }
        }
    }

    @MainActor
    private func loadPhoto(from item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data) else {
                throw BuilderError.imageTooLarge
            }
            selectedImage = image
            downloadedIPA = nil
            buildURL = nil
            statusMessage = "Icon selected. Ready to build."
        } catch {
            errorMessage = "Could not load that photo: \(error.localizedDescription)"
        }
    }

    private func saveToken() {
        let token = githubToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        isSavingToken = true
        do {
            try KeychainStore.saveToken(token)
            githubToken = ""
            hasSavedToken = true
            statusMessage = "GitHub token saved securely on this iPhone."
        } catch {
            errorMessage = error.localizedDescription
        }
        isSavingToken = false
    }

    @MainActor
    private func startBuild() {
        let cleanName = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAddress = websiteAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRepository = githubRepository.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleanName.isEmpty, cleanName.count <= 45 else {
            errorMessage = "Enter an app name between 1 and 45 characters."
            return
        }
        guard let components = URLComponents(string: cleanAddress),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            errorMessage = BuilderError.invalidWebsite.localizedDescription
            return
        }
        guard !cleanRepository.isEmpty else {
            errorMessage = BuilderError.invalidRepositoryName.localizedDescription
            return
        }
        guard let selectedImage else {
            errorMessage = "Choose an app icon photo first."
            return
        }

        isBuilding = true
        downloadedIPA = nil
        buildURL = nil
        statusMessage = "Preparing your build…"

        Task {
            defer { isBuilding = false }
            do {
                guard let token = try KeychainStore.loadToken(), !token.isEmpty else {
                    throw BuilderError.missingToken
                }
                let iconPayload = try IconCompressor.makePayload(from: selectedImage)
                let output = try await GitHubWorkflowClient().buildAndDownload(
                    token: token,
                    repositoryName: cleanRepository,
                    appName: cleanName,
                    websiteURL: cleanAddress,
                    iconBase64: iconPayload,
                    status: { message, runURL in
                        statusMessage = message
                        if let runURL { buildURL = runURL }
                    }
                )
                buildURL = output.runURL
                downloadedIPA = output.ipaURL
                statusMessage = "Your IPA is ready. Use Save / Share IPA to export it."
            } catch {
                errorMessage = error.localizedDescription
                statusMessage = "The build did not complete."
            }
        }
    }
}
