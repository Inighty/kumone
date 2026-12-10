import Foundation
import Testing
@testable import KumoneCore

private final class ScriptedAudioSourceProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var capturedRequests: [URLRequest] = []
    nonisolated(unsafe) static var statusCode = 200
    nonisolated(unsafe) static var responseBody = ""

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.capturedRequests.append(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: Self.statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.responseBody.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Unblock service tests", .serialized)
struct UnblockServiceTests {
    init() { TestUpstream.configure() }

    private func makeClient(statusCode: Int = 200, body: String) -> AudioSourceClient {
        ScriptedAudioSourceProtocol.capturedRequests = []
        ScriptedAudioSourceProtocol.statusCode = statusCode
        ScriptedAudioSourceProtocol.responseBody = body
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedAudioSourceProtocol.self]
        return AudioSourceClient(session: URLSession(configuration: configuration))
    }

    private func makeTrack(id: Int = 167882) throws -> Track {
        let data = Data(
            """
            {
              "id": \(id),
              "name": "清明雨上",
              "ar": [{"id": 5771, "name": "许嵩"}],
              "al": {"id": 16967, "name": "自定义", "picUrl": null},
              "dt": 219866
            }
            """.utf8
        )
        return try JSONDecoder().decode(Track.self, from: data)
    }

    @Test func pyncmdSendsBrowserHeadersAndResolvesHTTPSStream() async throws {
        let client = makeClient(
            body: #"{"url":"http://m701.music.126.net/example.mp3","br":320,"size":8797040,"from":"music.gdstudio.xyz"}"#
        )
        let track = try makeTrack()

        let resolution = await UnblockService.resolve(
            track,
            enabledSources: [.pyncmd],
            excluding: [],
            httpClient: client
        )

        #expect(resolution.source?.id == .pyncmd)
        #expect(resolution.source?.url.absoluteString == "https://m701.music.126.net/example.mp3")
        #expect(resolution.attemptedSources == [.pyncmd])

        let request = try #require(ScriptedAudioSourceProtocol.capturedRequests.first)
        #expect(request.url?.host == "music-api.gdstudio.xyz")
        #expect(request.value(forHTTPHeaderField: "User-Agent")?.contains("Chrome/149.0.0.0") == true)
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://music.gdstudio.xyz/")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json, text/javascript, */*; q=0.01")
    }

    @Test func pyncmdSupportsStringBitrateAndRejectsEmptyOrDeniedResponses() async throws {
        let track = try makeTrack()

        let stringBitrateClient = makeClient(
            body: #"{"url":"https://m701.music.126.net/example.mp3","br":"320"}"#
        )
        let stringBitrateResolution = await UnblockService.resolve(
            track,
            enabledSources: [.pyncmd],
            excluding: [],
            httpClient: stringBitrateClient
        )
        #expect(stringBitrateResolution.source?.url.absoluteString == "https://m701.music.126.net/example.mp3")

        let emptyURLClient = makeClient(body: #"{"url":"","br":320}"#)
        let emptyURLResolution = await UnblockService.resolve(
            track,
            enabledSources: [.pyncmd],
            excluding: [],
            httpClient: emptyURLClient
        )
        #expect(emptyURLResolution.source == nil)
        #expect(emptyURLResolution.attemptedSources == [.pyncmd])

        let deniedClient = makeClient(statusCode: 403, body: "Forbidden")
        let deniedResolution = await UnblockService.resolve(
            track,
            enabledSources: [.pyncmd],
            excluding: [],
            httpClient: deniedClient
        )
        #expect(deniedResolution.source == nil)
        #expect(deniedResolution.attemptedSources == [.pyncmd])
    }
}
