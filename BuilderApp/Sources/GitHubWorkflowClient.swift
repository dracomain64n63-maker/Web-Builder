import Foundation
import ZIPFoundation

struct GitHubWorkflowClient {
    private let apiRoot = "https://api.github.com"
    private let apiVersion = "2026-03-10"
    private let workflowPath = ".github/workflows/build.yml"
    private let pollInterval: UInt64 = 8
    private let buildTimeout: TimeInterval = 30 * 60

    struct BuildOutput {
        let ipaURL: URL
        let runURL: URL
    }

    func buildAndDownload(
        token: String,
        repositoryName: String,
        appName: String,
        websiteURL: String,
        iconBase64: String,
        status: @escaping @MainActor (String, URL?) -> Void
    ) async throws -> BuildOutput {
        let cleanRepository = repositoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidRepositoryName(cleanRepository) else {
            throw BuilderError.invalidRepositoryName
        }

        await status("Checking your GitHub account…", nil)
        let account = try await authenticatedUser(token: token)
        let repository = try await repositoryInfo(
            token: token,
            owner: account,
            name: cleanRepository
        )

        guard repository.owner.login.caseInsensitiveCompare(account) == .orderedSame else {
            throw BuilderError.repositoryOwnerMismatch
        }
        guard repository.isPrivate else {
            throw BuilderError.repositoryMustBePrivate
        }
        guard let defaultBranch = repository.defaultBranch, !defaultBranch.isEmpty else {
            throw BuilderError.repositoryNotInitialized
        }

        await status("Preparing the private build repository…", nil)
        try await installCompilerFiles(
            token: token,
            owner: account,
            repository: cleanRepository,
            branch: defaultBranch
        )

        await status("Sending your app details to GitHub…", nil)
        let dispatchTime = Date()
        let dispatch = try await dispatchBuild(
            token: token,
            owner: account,
            repository: cleanRepository,
            branch: defaultBranch,
            appName: appName,
            websiteURL: websiteURL,
            iconBase64: iconBase64
        )

        let run = try await waitForBuild(
            token: token,
            owner: account,
            repository: cleanRepository,
            runID: dispatch,
            branch: defaultBranch,
            dispatchedAt: dispatchTime,
            status: status
        )

        await status("Build finished. Downloading the IPA…", run.htmlURL)
        let ipaURL = try await downloadIPA(
            token: token,
            owner: account,
            repository: cleanRepository,
            runID: run.id,
            appName: appName
        )

        await status("IPA downloaded successfully.", nil)
        return BuildOutput(ipaURL: ipaURL, runURL: run.htmlURL)
    }

    // MARK: - Repository setup

    private func authenticatedUser(token: String) async throws -> String {
        let data = try await requestData(
            token: token,
            path: "/user"
        )
        let user = try JSONDecoder().decode(UserResponse.self, from: data)
        guard !user.login.isEmpty else { throw BuilderError.invalidResponse }
        return user.login
    }

    private func repositoryInfo(token: String, owner: String, name: String) async throws -> RepositoryResponse {
        let data = try await requestData(
            token: token,
            path: "/repos/\(owner)/\(name)"
        )
        return try JSONDecoder().decode(RepositoryResponse.self, from: data)
    }

    private func installCompilerFiles(
        token: String,
        owner: String,
        repository: String,
        branch: String
    ) async throws {
        let files: [(String, String)] = [
            (workflowPath, "WebsiteBuildWorkflow"),
            ("WebsiteApp/project.yml", "WebsiteAppProject"),
            ("WebsiteApp/Sources/WebsiteApp.swift", "WebsiteApp")
        ]

        for (destination, resourceName) in files {
            guard let resourceURL = Bundle.main.url(forResource: resourceName, withExtension: resourceName == "WebsiteApp" ? "swift" : "yml") else {
                throw BuilderError.missingCompilerResource(resourceName)
            }
            let contents = try Data(contentsOf: resourceURL)
            try await createOrUpdateFile(
                token: token,
                owner: owner,
                repository: repository,
                branch: branch,
                path: destination,
                contents: contents
            )
        }
    }

    private func createOrUpdateFile(
        token: String,
        owner: String,
        repository: String,
        branch: String,
        path: String,
        contents: Data
    ) async throws {
        let encodedPath = path.split(separator: "/").map {
            $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        let endpointPath = "/repos/\(owner)/\(repository)/contents/\(encodedPath)"

        var existingSHA: String?
        if let (data, response) = try await requestAllowingNotFound(token: token, path: endpointPath, query: "ref=\(branch)"),
           response.statusCode == 200 {
            let current = try JSONDecoder().decode(RepositoryFileResponse.self, from: data)
            existingSHA = current.sha
            if current.encoding == "base64",
               let currentContent = current.content,
               let decoded = Data(base64Encoded: currentContent.filter { !$0.isWhitespace }),
               decoded == contents {
                return
            }
        }

        var body: [String: Any] = [
            "message": "Prepare Website IPA compiler files",
            "content": contents.base64EncodedString(),
            "branch": branch
        ]
        if let existingSHA { body["sha"] = existingSHA }

        var request = makeRequest(token: token, path: endpointPath, method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await perform(request, expected: [200, 201])
    }

    // MARK: - Build dispatch and monitoring

    private func dispatchBuild(
        token: String,
        owner: String,
        repository: String,
        branch: String,
        appName: String,
        websiteURL: String,
        iconBase64: String
    ) async throws -> Int? {
        let path = "/repos/\(owner)/\(repository)/actions/workflows/build.yml/dispatches"
        var request = makeRequest(token: token, path: path, method: "POST", query: "return_run_details=true")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "ref": branch,
            "inputs": [
                "app_name": appName,
                "website_url": websiteURL,
                "icon_data": iconBase64
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await perform(request, expected: [200, 201, 202, 204])
        let dispatch = try? JSONDecoder().decode(DispatchResponse.self, from: data)
        return dispatch?.workflowRunID
    }

    private func waitForBuild(
        token: String,
        owner: String,
        repository: String,
        runID: Int?,
        branch: String,
        dispatchedAt: Date,
        status: @escaping @MainActor (String, URL?) -> Void
    ) async throws -> WorkflowRunResponse {
        let deadline = Date().addingTimeInterval(buildTimeout)
        var resolvedRunID = runID

        while Date() < deadline {
            if resolvedRunID == nil {
                resolvedRunID = try await findDispatchedRunID(
                    token: token,
                    owner: owner,
                    repository: repository,
                    branch: branch,
                    dispatchedAt: dispatchedAt
                )
            }

            if let resolvedRunID {
                let data = try await requestData(
                    token: token,
                    path: "/repos/\(owner)/\(repository)/actions/runs/\(resolvedRunID)"
                )
                let run = try JSONDecoder().decode(WorkflowRunResponse.self, from: data)
                await status(
                    run.status == "queued" ? "Build queued on GitHub…" : (run.status == "completed" ? "Build finished on GitHub." : "Building your IPA on a Mac…"),
                    run.htmlURL
                )
                if run.status == "completed" {
                    guard run.conclusion == "success" else {
                        throw BuilderError.buildFailed(run.conclusion ?? "unknown")
                    }
                    return run
                }
            } else {
                await status("Waiting for GitHub to register the build…", nil)
            }

            try await Task.sleep(nanoseconds: pollInterval * 1_000_000_000)
        }

        throw BuilderError.buildTimedOut
    }

    private func findDispatchedRunID(
        token: String,
        owner: String,
        repository: String,
        branch: String,
        dispatchedAt: Date
    ) async throws -> Int? {
        let path = "/repos/\(owner)/\(repository)/actions/runs"
        let data = try await requestData(
            token: token,
            path: path,
            query: "event=workflow_dispatch&branch=\(branch)&per_page=10"
        )
        let response = try JSONDecoder().decode(WorkflowRunsListResponse.self, from: data)
        let formatter = ISO8601DateFormatter()
        let matching = response.workflowRuns
            .filter { $0.path.hasSuffix("build.yml") }
            .compactMap { run -> (Int, Date)? in
                guard let date = formatter.date(from: run.createdAt), date >= dispatchedAt.addingTimeInterval(-10) else { return nil }
                return (run.id, date)
            }
            .sorted { $0.1 > $1.1 }
        return matching.first?.0
    }

    // MARK: - Artifact download

    private func downloadIPA(
        token: String,
        owner: String,
        repository: String,
        runID: Int,
        appName: String
    ) async throws -> URL {
        let artifactData = try await requestData(
            token: token,
            path: "/repos/\(owner)/\(repository)/actions/runs/\(runID)/artifacts"
        )
        let artifacts = try JSONDecoder().decode(ArtifactsResponse.self, from: artifactData)
        guard let artifact = artifacts.artifacts.first(where: { $0.name == "Website-IPA" && !$0.expired }) else {
            throw BuilderError.artifactMissing
        }

        let zipPath = "/repos/\(owner)/\(repository)/actions/artifacts/\(artifact.id)/zip"
        let archiveData = try await requestData(token: token, path: zipPath)
        let temporaryArchive = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebsiteIPA-\(UUID().uuidString).zip")
        try archiveData.write(to: temporaryArchive, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temporaryArchive) }

        let archive: Archive
        do {
            archive = try Archive(url: temporaryArchive, accessMode: .read)
        } catch {
            throw BuilderError.artifactExtraction("The downloaded GitHub artifact is not a readable ZIP archive.")
        }

        guard let ipaEntry = archive.first(where: { $0.path.lowercased().hasSuffix(".ipa") }) else {
            throw BuilderError.artifactExtraction("The GitHub artifact did not contain an IPA file.")
        }

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let buildsDirectory = documents.appendingPathComponent("Builds", isDirectory: true)
        try FileManager.default.createDirectory(at: buildsDirectory, withIntermediateDirectories: true)

        let slug = appName
            .components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "\(slug.isEmpty ? "WebsiteApp" : slug)-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).ipa"
        let destination = buildsDirectory.appendingPathComponent(filename)
        do {
            _ = try archive.extract(ipaEntry, to: destination)
        } catch {
            throw BuilderError.artifactExtraction("Could not extract the IPA: \(error.localizedDescription)")
        }
        return destination
    }

    // MARK: - HTTP helpers

    private func makeRequest(token: String, path: String, method: String = "GET", query: String? = nil) -> URLRequest {
        var urlString = apiRoot + path
        if let query, !query.isEmpty { urlString += "?\(query)" }
        let url = URL(string: urlString)!
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(apiVersion, forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    private func requestData(token: String, path: String, query: String? = nil) async throws -> Data {
        let request = makeRequest(token: token, path: path, query: query)
        let (data, _) = try await perform(request, expected: [200])
        return data
    }

    private func requestAllowingNotFound(
        token: String,
        path: String,
        query: String? = nil
    ) async throws -> (Data, HTTPURLResponse)? {
        let request = makeRequest(token: token, path: path, query: query)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BuilderError.invalidResponse }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else {
            throw apiError(data: data, status: http.statusCode)
        }
        return (data, http)
    }

    private func perform(_ request: URLRequest, expected: Set<Int>) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BuilderError.invalidResponse }
        guard expected.contains(http.statusCode) else {
            throw apiError(data: data, status: http.statusCode)
        }
        return (data, http)
    }

    private func apiError(data: Data, status: Int) -> BuilderError {
        let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
        return .github(message ?? "GitHub returned HTTP \(status). Check the repository and token permissions.")
    }

    private func isValidRepositoryName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 100,
              name.first != ".", name.last != ".",
              name.first != "-", name.last != "-" else { return false }
        return name.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
    }
}

// MARK: - GitHub API models

private struct UserResponse: Decodable {
    let login: String
}

private struct RepositoryOwner: Decodable {
    let login: String
}

private struct RepositoryResponse: Decodable {
    let owner: RepositoryOwner
    let `private`: Bool
    let defaultBranch: String?

    enum CodingKeys: String, CodingKey {
        case owner
        case `private`
        case defaultBranch = "default_branch"
    }

    var isPrivate: Bool { `private` }
}

private struct RepositoryFileResponse: Decodable {
    let sha: String
    let content: String?
    let encoding: String?
}

private struct DispatchResponse: Decodable {
    let workflowRunID: Int?

    enum CodingKeys: String, CodingKey {
        case workflowRunID = "workflow_run_id"
    }
}

private struct WorkflowRunResponse: Decodable {
    let id: Int
    let status: String
    let conclusion: String?
    let htmlURL: URL

    enum CodingKeys: String, CodingKey {
        case id, status, conclusion
        case htmlURL = "html_url"
    }
}

private struct WorkflowRunsListResponse: Decodable {
    let workflowRuns: [WorkflowRunSummary]

    enum CodingKeys: String, CodingKey {
        case workflowRuns = "workflow_runs"
    }
}

private struct WorkflowRunSummary: Decodable {
    let id: Int
    let path: String
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, path
        case createdAt = "created_at"
    }
}

private struct ArtifactsResponse: Decodable {
    let artifacts: [GitHubArtifact]
}

private struct GitHubArtifact: Decodable {
    let id: Int
    let name: String
    let expired: Bool
}

enum BuilderError: LocalizedError {
    case invalidResponse
    case invalidWebsite
    case missingToken
    case invalidRepositoryName
    case repositoryOwnerMismatch
    case repositoryMustBePrivate
    case repositoryNotInitialized
    case missingCompilerResource(String)
    case github(String)
    case buildFailed(String)
    case buildTimedOut
    case artifactMissing
    case artifactExtraction(String)
    case imageTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "GitHub returned an unreadable response."
        case .invalidWebsite:
            return "Enter a valid website address beginning with https://."
        case .missingToken:
            return "Save your GitHub token before starting a build."
        case .invalidRepositoryName:
            return "Enter a valid existing GitHub repository name."
        case .repositoryOwnerMismatch:
            return "The selected repository must belong to the GitHub account connected with this token."
        case .repositoryMustBePrivate:
            return "The build repository must be private. Choose a private repository you own."
        case .repositoryNotInitialized:
            return "The private repository has no default branch yet. Initialize it with a README on GitHub, then try again."
        case .missingCompilerResource(let name):
            return "The Builder is missing its embedded compiler file: \(name). Rebuild the Builder IPA from the complete project ZIP."
        case .github(let message):
            return "GitHub: \(message)"
        case .buildFailed(let reason):
            return "The GitHub build failed (\(reason)). Open the build run to inspect its logs."
        case .buildTimedOut:
            return "The build did not finish within 30 minutes. Check the GitHub Actions run before starting another build."
        case .artifactMissing:
            return "The build completed, but GitHub did not provide the Website-IPA artifact."
        case .artifactExtraction(let message):
            return message
        case .imageTooLarge:
            return "This image could not be compressed enough. Choose a simpler or smaller image."
        }
    }
}
