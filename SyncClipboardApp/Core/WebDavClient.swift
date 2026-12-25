import Foundation

enum WebDavError: LocalizedError {
    case invalidURL
    case unauthorized
    case httpStatus(Int, String)
    case emptyData
    case hashMismatch(expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "WebDAV 地址格式无效"
        case .unauthorized:
            return "WebDAV 认证失败 (401)，请检查用户名或应用密码"
        case .httpStatus(let code, let msg):
            return "HTTP \(code): \(msg)"
        case .emptyData:
            return "服务器返回空数据"
        case .hashMismatch(let expected, let actual):
            return "哈希校验不匹配 (期望 \(expected.prefix(8))..., 实际 \(actual.prefix(8))...)"
        }
    }
}

final class InsecureSessionDelegate: NSObject, URLSessionDelegate {
    let allowInsecure: Bool

    init(allowInsecure: Bool) {
        self.allowInsecure = allowInsecure
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if allowInsecure,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

enum RemoteProfileFetchResult {
    case notModified
    case modified(ProfileDto)
}

actor WebDavClient {
    private let baseURL: String
    private let authHeader: String?
    private let session: URLSession
    private var fileFolderEnsured = false
    private var lastProfileETag: String?
    private var lastProfileLastModified: String?

    init(config: SyncConfig) {
        self.baseURL = config.normalizedBaseURL
        if !config.username.isEmpty || !config.password.isEmpty {
            let raw = "\(config.username):\(config.password)"
            let b64 = Data(raw.utf8).base64EncodedString()
            self.authHeader = "Basic \(b64)"
        } else {
            self.authHeader = nil
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = min(30, Double(max(15, config.timeoutSeconds)))
        sessionCfg.timeoutIntervalForResource = Double(max(15, config.timeoutSeconds))
        sessionCfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        sessionCfg.urlCache = nil

        let delegate = InsecureSessionDelegate(allowInsecure: config.allowInsecureSSL)
        self.session = URLSession(configuration: sessionCfg, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    private func buildURL(segments: [String], trailingSlash: Bool = false) throws -> URL {
        guard !baseURL.isEmpty else { throw WebDavError.invalidURL }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/\\?#"))
        let encodedPath = segments.map { seg in
            seg.addingPercentEncoding(withAllowedCharacters: allowed) ?? seg
        }.joined(separator: "/")

        var full = encodedPath.isEmpty ? (baseURL + "/") : "\(baseURL)/\(encodedPath)"
        if trailingSlash && !full.hasSuffix("/") {
            full += "/"
        }
        guard let url = URL(string: full) else { throw WebDavError.invalidURL }
        return url
    }

    private func makeRequest(url: URL, method: String, contentType: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("SyncClipboardTS-iOS/1.0", forHTTPHeaderField: "User-Agent")
        if let authHeader = authHeader {
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        if let contentType = contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    /// 连通性测试并自动初始化远端根目录与 file 子目录
    func testAndInitializeDirectories() async throws -> String {
        let rootURL = try buildURL(segments: [])
        var propReq = makeRequest(url: rootURL, method: "PROPFIND")
        propReq.setValue("0", forHTTPHeaderField: "Depth")

        let (_, resp) = try await session.data(for: propReq)
        guard let http = resp as? HTTPURLResponse else {
            throw WebDavError.httpStatus(-1, "无效响应")
        }

        if http.statusCode == 401 {
            throw WebDavError.unauthorized
        }

        if http.statusCode == 404 {
            // 尝试自动 MKCOL 创建远端工作目录
            let mkReq = makeRequest(url: rootURL, method: "MKCOL")
            let (_, mkResp) = try await session.data(for: mkReq)
            if let mkHttp = mkResp as? HTTPURLResponse, !(200...299).contains(mkHttp.statusCode) && mkHttp.statusCode != 405 {
                throw WebDavError.httpStatus(mkHttp.statusCode, "远端根目录不存在且无法自动创建")
            }
        } else if !(200...299).contains(http.statusCode) {
            throw WebDavError.httpStatus(http.statusCode, "PROPFIND 探测失败")
        }

        try await ensureRemoteFileDirectory(force: true)
        return "WebDAV 连接正常 (HTTP \(http.statusCode))，目录已就绪"
    }

    /// 确保远端存在 /file 子目录
    func ensureRemoteFileDirectory(force: Bool = false) async throws {
        if fileFolderEnsured && !force { return }
        let fileDirURL = try buildURL(segments: [AppConstants.remoteFileFolder])
        var propReq = makeRequest(url: fileDirURL, method: "PROPFIND")
        propReq.setValue("0", forHTTPHeaderField: "Depth")

        let (_, propResp) = try await session.data(for: propReq)
        if let http = propResp as? HTTPURLResponse {
            if http.statusCode == 401 { throw WebDavError.unauthorized }
            if (200...299).contains(http.statusCode) {
                fileFolderEnsured = true
                return
            }
        }

        let mkReq = makeRequest(url: fileDirURL, method: "MKCOL")
        let (_, mkResp) = try await session.data(for: mkReq)
        if let mkHttp = mkResp as? HTTPURLResponse {
            if mkHttp.statusCode == 401 { throw WebDavError.unauthorized }
            if (200...299).contains(mkHttp.statusCode) || mkHttp.statusCode == 405 {
                fileFolderEnsured = true
                return
            }
            throw WebDavError.httpStatus(mkHttp.statusCode, "创建 /file 目录失败")
        }
    }

    /// 清除条件轮询缓存（在发生拉取/校验失败或手动强制刷新时调用）
    func resetProfileCache() {
        lastProfileETag = nil
        lastProfileLastModified = nil
    }

    /// 条件拉取远端 SyncClipboard.json（携带 If-None-Match / If-Modified-Since，命中 304 时零解析返回）
    func fetchProfileDto(conditional: Bool) async throws -> RemoteProfileFetchResult {
        let jsonURL = try buildURL(segments: [AppConstants.remoteMetadataFileName])
        var req = makeRequest(url: jsonURL, method: "GET")
        if conditional {
            if let etag = lastProfileETag, !etag.isEmpty {
                req.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastMod = lastProfileLastModified, !lastMod.isEmpty {
                req.setValue(lastMod, forHTTPHeaderField: "If-Modified-Since")
            }
        }
        let (data, resp) = try await session.data(for: req)

        guard let http = resp as? HTTPURLResponse else {
            throw WebDavError.httpStatus(-1, "无效响应")
        }
        if http.statusCode == 401 {
            throw WebDavError.unauthorized
        }
        if conditional && http.statusCode == 304 {
            return .notModified
        }
        if http.statusCode == 404 {
            lastProfileETag = nil
            lastProfileLastModified = nil
            // 对齐 SyncClipboard WebDavAdapter：远端尚无 SyncClipboard.json 时视为空文本 Profile
            return .modified(ProfileDto(
                type: .text,
                hash: CryptoHelper.sha256UpperHex(""),
                text: "",
                hasData: false
            ))
        }
        guard (200...299).contains(http.statusCode) else {
            throw WebDavError.httpStatus(http.statusCode, "拉取 SyncClipboard.json 失败")
        }
        lastProfileETag = http.value(forHTTPHeaderField: "ETag")
        lastProfileLastModified = http.value(forHTTPHeaderField: "Last-Modified")
        if data.isEmpty {
            return .modified(ProfileDto(type: .text, hash: CryptoHelper.sha256UpperHex(""), text: "", hasData: false))
        }
        return .modified(try JSONDecoder().decode(ProfileDto.self, from: data))
    }

    /// 拉取远端 SyncClipboard.json（强制获取完整 DTO）
    func getProfileDto() async throws -> ProfileDto {
        switch try await fetchProfileDto(conditional: false) {
        case .modified(let dto):
            return dto
        case .notModified:
            throw WebDavError.httpStatus(304, "服务端返回意外的 304 响应")
        }
    }

    /// 推送 SyncClipboard.json
    func putProfileDto(_ dto: ProfileDto) async throws {
        let jsonURL = try buildURL(segments: [AppConstants.remoteMetadataFileName])
        var req = makeRequest(url: jsonURL, method: "PUT", contentType: "application/json; charset=utf-8")
        let encoder = JSONEncoder()
        let body = try encoder.encode(dto)

        let (_, resp) = try await session.upload(for: req, from: body)
        guard let http = resp as? HTTPURLResponse else {
            throw WebDavError.httpStatus(-1, "无效响应")
        }
        if http.statusCode == 401 { throw WebDavError.unauthorized }
        if http.statusCode == 404 || http.statusCode == 409 {
            // 可能父目录尚未建立，尝试初始化一次再重传
            _ = try? await testAndInitializeDirectories()
            req = makeRequest(url: jsonURL, method: "PUT", contentType: "application/json; charset=utf-8")
            let (_, retryResp) = try await session.upload(for: req, from: body)
            guard let retryHttp = retryResp as? HTTPURLResponse else {
                throw WebDavError.httpStatus(-1, "无效响应")
            }
            if retryHttp.statusCode == 401 { throw WebDavError.unauthorized }
            guard (200...299).contains(retryHttp.statusCode) else {
                throw WebDavError.httpStatus(retryHttp.statusCode, "上传 SyncClipboard.json 失败")
            }
            lastProfileETag = retryHttp.value(forHTTPHeaderField: "ETag")
            lastProfileLastModified = retryHttp.value(forHTTPHeaderField: "Last-Modified")
            return
        }
        guard (200...299).contains(http.statusCode) else {
            throw WebDavError.httpStatus(http.statusCode, "上传 SyncClipboard.json 失败")
        }
        lastProfileETag = http.value(forHTTPHeaderField: "ETag")
        lastProfileLastModified = http.value(forHTTPHeaderField: "Last-Modified")
    }

    /// 上传二进制附件到 /file/{fileName}
    func putTransferFile(fileName: String, data: Data) async throws {
        try await ensureRemoteFileDirectory()
        let pureName = (fileName as NSString).lastPathComponent
        let fileURL = try buildURL(segments: [AppConstants.remoteFileFolder, pureName])
        let req = makeRequest(url: fileURL, method: "PUT", contentType: "application/octet-stream")

        let (_, resp) = try await session.upload(for: req, from: data)
        guard let http = resp as? HTTPURLResponse else {
            throw WebDavError.httpStatus(-1, "无效响应")
        }
        if http.statusCode == 401 { throw WebDavError.unauthorized }
        if http.statusCode == 404 || http.statusCode == 409 {
            try await ensureRemoteFileDirectory(force: true)
            let (_, retryResp) = try await session.upload(for: req, from: data)
            guard let retryHttp = retryResp as? HTTPURLResponse else {
                throw WebDavError.httpStatus(-1, "无效响应")
            }
            if retryHttp.statusCode == 401 { throw WebDavError.unauthorized }
            guard (200...299).contains(retryHttp.statusCode) else {
                throw WebDavError.httpStatus(retryHttp.statusCode, "上传附件 \(pureName) 失败")
            }
            return
        }
        guard (200...299).contains(http.statusCode) else {
            throw WebDavError.httpStatus(http.statusCode, "上传附件 \(pureName) 失败")
        }
    }

    /// 从 /file/{fileName} 下载附件数据
    func getTransferFile(fileName: String) async throws -> Data {
        let pureName = (fileName as NSString).lastPathComponent
        let fileURL = try buildURL(segments: [AppConstants.remoteFileFolder, pureName])
        let req = makeRequest(url: fileURL, method: "GET")
        let (data, resp) = try await session.data(for: req)

        guard let http = resp as? HTTPURLResponse else {
            throw WebDavError.httpStatus(-1, "无效响应")
        }
        if http.statusCode == 401 { throw WebDavError.unauthorized }
        guard (200...299).contains(http.statusCode) else {
            throw WebDavError.httpStatus(http.statusCode, "下载附件 \(pureName) 失败")
        }
        return data
    }

    /// 流式下载远端 /file/{fileName} 到本地磁盘（避免大文件占用内存峰值）
    func downloadTransferFile(fileName: String, to destinationURL: URL) async throws {
        let pureName = (fileName as NSString).lastPathComponent
        let fileURL = try buildURL(segments: [AppConstants.remoteFileFolder, pureName])
        let req = makeRequest(url: fileURL, method: "GET")
        let (tempURL, resp) = try await session.download(for: req)

        let fm = FileManager.default
        guard let http = resp as? HTTPURLResponse else {
            try? fm.removeItem(at: tempURL)
            throw WebDavError.httpStatus(-1, "无效响应")
        }
        if http.statusCode == 401 {
            try? fm.removeItem(at: tempURL)
            throw WebDavError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            try? fm.removeItem(at: tempURL)
            throw WebDavError.httpStatus(http.statusCode, "下载附件 \(pureName) 失败")
        }

        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tempURL, to: destinationURL)
    }

    /// 流式上传本地磁盘文件到远端 /file/{fileName}
    func putTransferFile(fileName: String, fromFile localFileURL: URL) async throws {
        try await ensureRemoteFileDirectory()
        let pureName = (fileName as NSString).lastPathComponent
        let fileURL = try buildURL(segments: [AppConstants.remoteFileFolder, pureName])
        let req = makeRequest(url: fileURL, method: "PUT", contentType: "application/octet-stream")

        let (_, resp) = try await session.upload(for: req, fromFile: localFileURL)
        guard let http = resp as? HTTPURLResponse else {
            throw WebDavError.httpStatus(-1, "无效响应")
        }
        if http.statusCode == 401 { throw WebDavError.unauthorized }
        if http.statusCode == 404 || http.statusCode == 409 {
            try await ensureRemoteFileDirectory(force: true)
            let (_, retryResp) = try await session.upload(for: req, fromFile: localFileURL)
            guard let retryHttp = retryResp as? HTTPURLResponse else {
                throw WebDavError.httpStatus(-1, "无效响应")
            }
            if retryHttp.statusCode == 401 { throw WebDavError.unauthorized }
            guard (200...299).contains(retryHttp.statusCode) else {
                throw WebDavError.httpStatus(retryHttp.statusCode, "上传附件 \(pureName) 失败")
            }
            return
        }
        guard (200...299).contains(http.statusCode) else {
            throw WebDavError.httpStatus(http.statusCode, "上传附件 \(pureName) 失败")
        }
    }

    /// 带瞬态错误重试的通用请求包装器（对齐原版 RetryTimes）
    nonisolated func withRetry<T>(retryTimes: Int, operation: () async throws -> T) async throws -> T {
        let attempts = max(0, min(5, retryTimes))
        var lastError: Error?
        for idx in 0...attempts {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch let err as WebDavError {
                lastError = err
                switch err {
                case .unauthorized, .invalidURL:
                    throw err
                case .httpStatus(let code, _) where (400...499).contains(code) && code != 408 && code != 429:
                    throw err
                default:
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }

            if idx < attempts {
                let delayNs = UInt64(min(8, idx + 1)) * 1_000_000_000
                try await Task.sleep(nanoseconds: delayNs)
            }
        }
        throw lastError ?? WebDavError.httpStatus(-1, "请求重试失败")
    }

    /// 推送前清理远端 /file/ 目录下的旧临时附件（对齐 SyncClipboard WebDavAdapter.CleanupTempFilesAsync）
    func cleanupRemoteTransferFiles(precise: Bool) async throws {
        if precise {
            try await cleanupRemoteTransferFilesPrecisely()
            return
        }

        let fileDirURL = try buildURL(segments: [AppConstants.remoteFileFolder], trailingSlash: true)
        do {
            try await deleteResource(at: fileDirURL)
            fileFolderEnsured = false
            try await ensureRemoteFileDirectory(force: true)
        } catch WebDavError.unauthorized {
            throw WebDavError.unauthorized
        } catch WebDavError.httpStatus {
            // 部分 WebDAV 网盘拒绝直接 DELETE 整个文件夹（如 403/405/409），自动降级为列目录逐项删除
            try await cleanupRemoteTransferFilesPrecisely()
        }
    }

    /// 精细逐项清理 /file/ 目录下的子文件/子目录（不删除 /file 目录本身）
    private func cleanupRemoteTransferFilesPrecisely() async throws {
        let fileDirURL = try buildURL(segments: [AppConstants.remoteFileFolder], trailingSlash: true)

        var listReq = makeRequest(url: fileDirURL, method: "PROPFIND", contentType: "application/xml; charset=utf-8")
        listReq.setValue("1", forHTTPHeaderField: "Depth")
        listReq.httpBody = Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><d:propfind xmlns:d=\"DAV:\"><d:prop><d:resourcetype/></d:prop></d:propfind>".utf8)

        let (data, resp) = try await session.data(for: listReq)
        guard let http = resp as? HTTPURLResponse else {
            throw WebDavError.httpStatus(-1, "无效响应")
        }
        if http.statusCode == 401 { throw WebDavError.unauthorized }
        if http.statusCode == 404 {
            fileFolderEnsured = false
            try await ensureRemoteFileDirectory(force: true)
            return
        }
        guard (200...299).contains(http.statusCode) else {
            throw WebDavError.httpStatus(http.statusCode, "列举 /file 目录失败")
        }

        fileFolderEnsured = true
        let hrefs = WebDavPropfindParser.parseHrefs(from: data)
        var targetURLs: [URL] = []
        var seen = Set<String>()

        for href in hrefs {
            guard let item = Self.extractSubItem(fromHref: href, fileDirURL: fileDirURL) else {
                continue
            }
            if let itemURL = try? buildURL(segments: [AppConstants.remoteFileFolder] + item.segments, trailingSlash: item.isDirectory),
               seen.insert(itemURL.absoluteString).inserted {
                targetURLs.append(itemURL)
            }
        }

        for targetURL in targetURLs {
            do {
                try await deleteResource(at: targetURL)
            } catch WebDavError.unauthorized {
                throw WebDavError.unauthorized
            } catch {
                // 对齐原版 CleanupTempFilesPreciselyAsync：忽略单个条目删除失败，继续清理其余项
            }
        }
    }

    private func deleteResource(at url: URL) async throws {
        let req = makeRequest(url: url, method: "DELETE")
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw WebDavError.httpStatus(-1, "无效响应")
        }
        if http.statusCode == 401 {
            throw WebDavError.unauthorized
        }
        if (200...299).contains(http.statusCode) || http.statusCode == 404 {
            return
        }
        throw WebDavError.httpStatus(http.statusCode, "删除远端资源失败")
    }

    private static func trimSlashes(_ path: String) -> String {
        var result = path
        while result.hasPrefix("/") { result.removeFirst() }
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }

    private static func extractSubItem(fromHref rawHref: String, fileDirURL: URL) -> (segments: [String], isDirectory: Bool)? {
        let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let decodedPath: String
        if let fullURL = URL(string: trimmed), fullURL.scheme != nil {
            decodedPath = fullURL.path
        } else {
            let pathOnly = trimmed.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
            let noFragment = pathOnly.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? pathOnly
            decodedPath = noFragment.removingPercentEncoding ?? noFragment
        }

        let isDirectory = decodedPath.hasSuffix("/")
        let normalizedItem = trimSlashes(decodedPath)
        let normalizedFileDir = trimSlashes(fileDirURL.path)

        // 跳过 /file 目录本身以及上级路径
        if normalizedItem.isEmpty || normalizedItem == normalizedFileDir {
            return nil
        }

        let relativePath: String
        if !normalizedFileDir.isEmpty && normalizedItem.hasPrefix(normalizedFileDir + "/") {
            relativePath = String(normalizedItem.dropFirst(normalizedFileDir.count + 1))
        } else if normalizedItem == AppConstants.remoteFileFolder {
            return nil
        } else if let range = normalizedItem.range(of: "/\(AppConstants.remoteFileFolder)/") {
            relativePath = String(normalizedItem[range.upperBound...])
        } else if normalizedItem.hasPrefix("\(AppConstants.remoteFileFolder)/") {
            relativePath = String(normalizedItem.dropFirst(AppConstants.remoteFileFolder.count + 1))
        } else {
            return nil
        }

        let subSegments = relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard !subSegments.isEmpty else { return nil }
        return (subSegments, isDirectory)
    }
}

private final class WebDavPropfindParser: NSObject, XMLParserDelegate {
    private var hrefs: [String] = []
    private var inResponse = false
    private var inHref = false
    private var currentHrefBuffer = ""
    private var currentHref: String?

    static func parseHrefs(from data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        let delegate = WebDavPropfindParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.hrefs
    }

    private static func localName(of elementName: String) -> String {
        if let last = elementName.split(separator: ":").last {
            return last.lowercased()
        }
        return elementName.lowercased()
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = Self.localName(of: elementName)
        if name == "response" {
            inResponse = true
            currentHref = nil
        } else if inResponse && currentHref == nil && name == "href" {
            inHref = true
            currentHrefBuffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inHref {
            currentHrefBuffer += string
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = Self.localName(of: elementName)
        if name == "href" && inHref {
            inHref = false
            currentHref = currentHrefBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if name == "response" && inResponse {
            if let href = currentHref, !href.isEmpty {
                hrefs.append(href)
            }
            inResponse = false
            currentHref = nil
        }
    }
}
