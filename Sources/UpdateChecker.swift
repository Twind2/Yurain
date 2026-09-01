import Foundation

enum UpdateState: Equatable {
    case idle
    case checking
    case upToDate(String)
    case available(version: String, url: URL)
    case failed(String)

    var detail: String {
        switch self {
        case .idle: return "尚未检查更新"
        case .checking: return "正在从 GitHub 检查最新版本…"
        case .upToDate(let version): return "当前已是最新版本（\(version)）"
        case .available(let version, _): return "发现新版本：\(version)"
        case .failed(let message): return "检查失败：\(message)"
        }
    }

    var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

    var hasUpdate: Bool {
        if case .available = self { return true }
        return false
    }
}

struct GitHubReleaseInfo {
    let tagName: String
    let url: URL
}

enum UpdateVersion {
    static func displayName(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.first == "v" || value.first == "V" { value.removeFirst() }
        return value.isEmpty ? raw : value
    }

    static func isNewer(_ remote: String, than current: String) -> Bool {
        let remoteComponents = components(remote)
        let currentComponents = components(current)
        guard !remoteComponents.isEmpty, !currentComponents.isEmpty else { return false }
        let count = max(remoteComponents.count, currentComponents.count)
        for index in 0..<count {
            let remoteValue = index < remoteComponents.count ? remoteComponents[index] : 0
            let currentValue = index < currentComponents.count ? currentComponents[index] : 0
            if remoteValue != currentValue { return remoteValue > currentValue }
        }
        return false
    }

    private static func components(_ raw: String) -> [Int] {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.first == "v" || value.first == "V" { value.removeFirst() }
        return value.split(separator: ".", omittingEmptySubsequences: true).map { component in
            let numericPart = component.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true).first ?? ""
            return Int(numericPart) ?? 0
        }
    }
}

enum GitHubUpdateError: LocalizedError {
    case invalidResponse
    case httpStatus(Int)
    case invalidRelease

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "GitHub 返回了无效响应"
        case .httpStatus(let status): return "GitHub 请求失败（HTTP \(status)）"
        case .invalidRelease: return "GitHub 返回的版本信息不完整"
        }
    }
}

final class GitHubUpdateChecker {
    static let shared = GitHubUpdateChecker()
    static let latestReleaseURL = URL(string: "https://api.github.com/repos/Twind2/Yurain/releases/latest")!

    private let endpoint: URL

    init(endpoint: URL = GitHubUpdateChecker.latestReleaseURL) {
        self.endpoint = endpoint
    }

    @discardableResult
    func check(completion: @escaping (Result<GitHubReleaseInfo, Error>) -> Void) -> URLSessionDataTask {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Yurain", forHTTPHeaderField: "User-Agent")

        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                completion(.failure(GitHubUpdateError.invalidResponse))
                return
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                completion(.failure(GitHubUpdateError.httpStatus(httpResponse.statusCode)))
                return
            }
            guard let data else {
                completion(.failure(GitHubUpdateError.invalidResponse))
                return
            }

            do {
                let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
                guard !payload.tagName.isEmpty, let url = URL(string: payload.htmlURL), url.scheme != nil else {
                    completion(.failure(GitHubUpdateError.invalidRelease))
                    return
                }
                completion(.success(GitHubReleaseInfo(tagName: payload.tagName, url: url)))
            } catch {
                completion(.failure(error))
            }
        }
        task.resume()
        return task
    }

    private struct GitHubReleasePayload: Decodable {
        let tagName: String
        let htmlURL: String

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
        }
    }
}
