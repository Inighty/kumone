import Foundation

struct CompletedDownload: Codable {
    let token: String
    let statusCode: Int
    let mimeType: String?
    let fileName: String
}

enum DownloadFileProtection {
    static func prepareDirectory(_ url: URL) throws {
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
        relaxIntermediateProtection(to: url)
        #else
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #endif
        protect(url)
    }

    static func protect(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }

    #if os(iOS)
    /// Ensure ancestors inside Application Support do not retain Class A protection
    /// when a download completes while the device is locked.
    private static func relaxIntermediateProtection(to url: URL) {
        let root = KumonePaths.applicationSupport.standardizedFileURL
        let target = url.standardizedFileURL
        guard target.path == root.path || target.path.hasPrefix(root.path + "/") else { return }
        var current = target
        while current.path.count >= root.path.count {
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: current.path)
            if current == root { break }
            current = current.deletingLastPathComponent()
        }
        let parent = root.deletingLastPathComponent()
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: parent.path)
    }
    #endif
}

enum DownloadTransportEvent {
    case progress(token: String, received: Int64, expected: Int64)
    case waiting(token: String)
    case finished(CompletedDownload)
    case failed(token: String, domain: String, code: Int, resumeData: Data?)
    case backgroundEventsFinished
}

@MainActor
protocol DownloadTransport: AnyObject {
    var events: AsyncStream<DownloadTransportEvent> { get }
    var inbox: URL { get }
    /// Active task tokens and the bytes already written by URLSession.
    func restoreTasks() async -> [String: Int64]
    func completedDownloads() throws -> [CompletedDownload]
    func start(resource: OfflineAudioResource, token: String, allowsMetered: Bool, resumeData: Data?)
    func enableInProcessFallback()
    func pause(token: String) async -> Data?
    func cancel(token: String)
    func acknowledge(_ receipt: CompletedDownload)
}

extension DownloadTransport {
    func enableInProcessFallback() {}
}

/// The delegate first moves system temporary files into a durable inbox. The
/// receipt lets the manager recover a completion even if the app dies before
/// importing the audio or saving its final job state.
final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let inbox: URL
    let continuation: AsyncStream<DownloadTransportEvent>.Continuation
    private var progressDates: [String: Date] = [:]

    init(inbox: URL, continuation: AsyncStream<DownloadTransportEvent>.Continuation) {
        self.inbox = inbox
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let token = downloadTask.taskDescription, Self.validToken(token) else { return }
        guard let response = downloadTask.response as? HTTPURLResponse else {
            continuation.yield(.failed(token: token, domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse, resumeData: nil))
            return
        }
        if let url = response.url { CDNHost.markReachable(url) }
        do {
            try DownloadFileProtection.prepareDirectory(inbox)
            let fileName = "\(token).audio"
            let destination = inbox.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try Self.stageDownloadedFile(from: location, to: destination)
            DownloadFileProtection.protect(destination)
            let receipt = CompletedDownload(token: token, statusCode: response.statusCode, mimeType: response.mimeType, fileName: fileName)
            let receiptURL = inbox.appendingPathComponent("\(token).json")
            try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
            DownloadFileProtection.protect(receiptURL)
            continuation.yield(.finished(receipt))
        } catch {
            let error = error as NSError
            continuation.yield(.failed(token: token, domain: error.domain, code: error.code, resumeData: nil))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let token = downloadTask.taskDescription else { return }
        let now = Date()
        guard now.timeIntervalSince(progressDates[token] ?? .distantPast) >= 0.25 || totalBytesWritten == totalBytesExpectedToWrite else { return }
        progressDates[token] = now
        continuation.yield(.progress(token: token, received: totalBytesWritten, expected: totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        if let token = task.taskDescription { continuation.yield(.waiting(token: token)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let token = task.taskDescription else { return }
        progressDates[token] = nil
        if let url = task.response?.url { CDNHost.markReachable(url) }
        guard let error = error as NSError? else { return }
        if task.response == nil, let url = task.currentRequest?.url ?? task.originalRequest?.url {
            _ = CDNHost.failover(from: url, after: error)
        }
        continuation.yield(.failed(token: token, domain: error.domain, code: error.code,
                                   resumeData: error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        continuation.yield(.backgroundEventsFinished)
    }

    static func validToken(_ value: String) -> Bool {
        let parts = value.split(separator: ".")
        return parts.count == 2 && parts.allSatisfy { UUID(uuidString: String($0)) != nil }
    }

    /// Copy out of `nsurlsessiond`'s temporary directory so moving never mutates
    /// daemon-owned paths or carries over restrictive attributes; fall back to
    /// move only when the copy hits out-of-space.
    private static func stageDownloadedFile(from source: URL, to destination: URL) throws {
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }
}

@MainActor
final class BackgroundDownloadTransport: DownloadTransport {
    nonisolated static let identifier = "sb.moe.kumone.offline-downloads.v1"
    let events: AsyncStream<DownloadTransportEvent>
    let inbox: URL
    private let session: URLSession
    private var fallbackSession: URLSession?
    private let hasBackgroundIdentifier: Bool
    private var useInProcessFallback = false
    private let delegate: DownloadSessionDelegate
    private let delegateQueue: OperationQueue
    private var tasks: [String: URLSessionDownloadTask] = [:]

    init(inbox: URL, backgroundIdentifier: String? = BackgroundDownloadTransport.identifier) {
        self.inbox = inbox
        self.hasBackgroundIdentifier = backgroundIdentifier != nil
        let stream = AsyncStream<DownloadTransportEvent>.makeStream()
        events = stream.stream
        delegate = DownloadSessionDelegate(inbox: inbox, continuation: stream.continuation)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        delegateQueue = queue
        let config = backgroundIdentifier.map(URLSessionConfiguration.background(withIdentifier:)) ?? .ephemeral
        Self.configure(config)
        session = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
    }

    private static func configure(_ config: URLSessionConfiguration) {
        config.waitsForConnectivity = true
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 2
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
    }

    func enableInProcessFallback() {
        useInProcessFallback = true
    }

    private var activeSession: URLSession {
        guard useInProcessFallback else { return session }
        if let fallbackSession { return fallbackSession }
        let config: URLSessionConfiguration = hasBackgroundIdentifier ? .default : .ephemeral
        Self.configure(config)
        let created = URLSession(configuration: config, delegate: delegate, delegateQueue: delegateQueue)
        fallbackSession = created
        return created
    }

    func restoreTasks() async -> [String: Int64] {
        let existing = await session.allTasks
        var received: [String: Int64] = [:]
        for task in existing {
            guard let download = task as? URLSessionDownloadTask, let token = task.taskDescription,
                  DownloadSessionDelegate.validToken(token) else { task.cancel(); continue }
            tasks[token] = download
            received[token] = max(0, download.countOfBytesReceived)
        }
        return received
    }

    func completedDownloads() throws -> [CompletedDownload] {
        guard FileManager.default.fileExists(atPath: inbox.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let receipt = try? JSONDecoder().decode(CompletedDownload.self, from: Data(contentsOf: url)),
                      DownloadSessionDelegate.validToken(receipt.token), receipt.fileName == "\(receipt.token).audio" else { return nil }
                return receipt
            }
    }

    func start(resource: OfflineAudioResource, token: String, allowsMetered: Bool, resumeData: Data?) {
        let preferred = CDNHost.preferred(for: resource.url)
        var request = URLRequest(url: preferred)
        request.allowsCellularAccess = allowsMetered
        request.allowsExpensiveNetworkAccess = allowsMetered
        request.allowsConstrainedNetworkAccess = allowsMetered
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let target = activeSession
        let task = resumeData.map { target.downloadTask(withResumeData: $0) } ?? target.downloadTask(with: request)
        task.taskDescription = token
        tasks[token] = task
        task.resume()
    }

    func pause(token: String) async -> Data? {
        guard let task = tasks.removeValue(forKey: token) else { return nil }
        return await withCheckedContinuation { continuation in
            task.cancel { continuation.resume(returning: $0) }
        }
    }

    func cancel(token: String) { tasks.removeValue(forKey: token)?.cancel() }

    func acknowledge(_ receipt: CompletedDownload) {
        tasks[receipt.token] = nil
        try? FileManager.default.removeItem(at: inbox.appendingPathComponent(receipt.fileName))
        try? FileManager.default.removeItem(at: inbox.appendingPathComponent("\(receipt.token).json"))
    }

    func shutdown() {
        session.invalidateAndCancel()
        fallbackSession?.invalidateAndCancel()
        delegate.continuation.finish()
    }
}
