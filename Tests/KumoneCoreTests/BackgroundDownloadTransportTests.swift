import Foundation
import Testing
@testable import KumoneCore

private final class NonHTTPDownloadTask: URLSessionDownloadTask, @unchecked Sendable {
    override var response: URLResponse? {
        URLResponse(url: URL(string: "file:///audio")!, mimeType: "audio/mpeg", expectedContentLength: 0, textEncodingName: nil)
    }
}

private final class HTTPDownloadTask: URLSessionDownloadTask, @unchecked Sendable {
    override var response: URLResponse? {
        HTTPURLResponse(url: URL(string: "https://example.test/audio.mp3")!, statusCode: 200,
                        httpVersion: nil, headerFields: ["Content-Type": "audio/mpeg"])
    }
}

@Suite("Background download response validation")
struct BackgroundDownloadTransportTests {
    @Test func nonHTTPResponseReportsFailureForItsJob() async {
        let stream = AsyncStream<DownloadTransportEvent>.makeStream()
        let delegate = DownloadSessionDelegate(inbox: FileManager.default.temporaryDirectory, continuation: stream.continuation)
        let task = NonHTTPDownloadTask()
        let token = "\(UUID()).\(UUID())"
        task.taskDescription = token
        delegate.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: URL(fileURLWithPath: "/unused"))
        stream.continuation.finish()
        var iterator = stream.stream.makeAsyncIterator()
        guard case let .failed(received, domain, code, data) = await iterator.next() else {
            Issue.record("A non-HTTP response did not emit a failure")
            return
        }
        #expect(received == token && domain == NSURLErrorDomain && code == NSURLErrorBadServerResponse && data == nil)
    }

    @Test func stagingCopiesDownloadedFileWithoutRemovingSystemSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kumone-transport-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("CFNetworkDownload_test.tmp")
        let payload = Data("audio-bytes".utf8)
        try payload.write(to: source)
        let inbox = root.appendingPathComponent("inbox", isDirectory: true)
        let stream = AsyncStream<DownloadTransportEvent>.makeStream()
        let delegate = DownloadSessionDelegate(inbox: inbox, continuation: stream.continuation)
        let task = HTTPDownloadTask()
        let token = "\(UUID()).\(UUID())"
        task.taskDescription = token
        delegate.urlSession(.shared, downloadTask: task, didFinishDownloadingTo: source)
        stream.continuation.finish()
        var iterator = stream.stream.makeAsyncIterator()
        guard case let .finished(receipt) = await iterator.next() else {
            Issue.record("Expected finished receipt after copying downloaded file")
            return
        }
        #expect(receipt.token == token)
        #expect(FileManager.default.fileExists(atPath: source.path))
        let copied = inbox.appendingPathComponent(receipt.fileName)
        #expect(try Data(contentsOf: copied) == payload)
        #expect(try copied.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }
}
