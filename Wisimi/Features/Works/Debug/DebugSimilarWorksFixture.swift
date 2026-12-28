#if DEBUG
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum DebugSimilarWorksFixture {
    nonisolated static let workID = 900001
    nonisolated static let resumeTrackID = "similar-track-1"
    nonisolated static let resumeTrackTitle = "01 雨夜书房 · 窗外细雨.mp3"
    nonisolated static let detailTags: [String] = [
        "雨声", "耳语", "助眠", "朗读", "环境音", "轻声陪伴", "夜间电台",
        "双耳录声", "掏耳朵", "心跳", "翻书声", "柴火", "纯爱", "治愈"
    ]

    nonisolated static var detailTagObjects: [[String: Any]] {
        detailTags.enumerated().map { index, name in
            ["id": index + 1, "name": name]
        }
    }

    static func client() -> ASMRClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SimilarWorksFixtureProtocol.self]
        return ASMRClient(session: URLSession(configuration: configuration))
    }

    nonisolated static func detailCoverURL() -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wisimi-debug-detail-cover.png")
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        guard let data = detailCoverPNGData() else { return nil }
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    nonisolated static func detailCoverPNGData() -> Data? {
        let width = 800
        let height = 600
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        let skyColors = [
            CGColor(srgbRed: 0.23, green: 0.14, blue: 0.42, alpha: 1),
            CGColor(srgbRed: 0.47, green: 0.25, blue: 0.48, alpha: 1),
            CGColor(srgbRed: 0.87, green: 0.47, blue: 0.37, alpha: 1)
        ] as CFArray
        let skyLocations: [CGFloat] = [0, 0.55, 1]
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: skyColors, locations: skyLocations) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: CGFloat(height)),
                end: CGPoint(x: CGFloat(width), y: 0),
                options: []
            )
        }

        let glowColors = [
            CGColor(srgbRed: 0.98, green: 0.77, blue: 0.52, alpha: 0.85),
            CGColor(srgbRed: 0.92, green: 0.53, blue: 0.38, alpha: 0.30),
            CGColor(srgbRed: 0.92, green: 0.53, blue: 0.38, alpha: 0)
        ] as CFArray
        let glowLocations: [CGFloat] = [0, 0.45, 1]
        if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: glowLocations) {
            let center = CGPoint(x: CGFloat(width) * 0.68, y: CGFloat(height) * 0.62)
            context.drawRadialGradient(
                glow,
                startCenter: center,
                startRadius: 20,
                endCenter: center,
                endRadius: 260,
                options: []
            )
        }

        context.setFillColor(CGColor(srgbRed: 0.12, green: 0.10, blue: 0.26, alpha: 0.92))
        let hill = CGMutablePath()
        hill.move(to: CGPoint(x: 0, y: 0))
        hill.addLine(to: CGPoint(x: 0, y: 170))
        hill.addQuadCurve(to: CGPoint(x: 420, y: 150), control: CGPoint(x: 200, y: 245))
        hill.addQuadCurve(to: CGPoint(x: CGFloat(width), y: 125), control: CGPoint(x: 620, y: 90))
        hill.addLine(to: CGPoint(x: CGFloat(width), y: 0))
        hill.closeSubpath()
        context.addPath(hill)
        context.fillPath()

        context.setFillColor(CGColor(srgbRed: 1, green: 0.94, blue: 0.84, alpha: 0.92))
        context.fillEllipse(in: CGRect(x: 500, y: 335, width: 88, height: 88))
        context.setFillColor(CGColor(srgbRed: 0.42, green: 0.23, blue: 0.47, alpha: 0.96))
        context.fillEllipse(in: CGRect(x: 526, y: 350, width: 78, height: 78))

        guard let cgImage = context.makeImage() else { return nil }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }
}

nonisolated private final class SimilarWorksFixtureProtocol: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let env = ProcessInfo.processInfo.environment
        let screen = env["WISIMI_DEBUG_SCREEN"] ?? "similar"
        let includeDetailTags = env["WISIMI_DEBUG_DETAIL_TAGS"] == "1"
        let includeOnlineTracks = includeDetailTags || env["WISIMI_DEBUG_ONLINE_RESUME"] == "1"
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let path = url.path
        var body: [String: Any] = [:]
        if let data = request.httpBody {
            body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        } else if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        }
        let page = body["page"] as? Int ?? 1
        let pageSize = screen == "similar-pagination" || screen == "similar-page-error" ? 2 : 20
        if path.hasSuffix("item-neighbors"), screen == "similar-error" || screen == "similar-page-error" && page == 2 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let json: Any
        if path.contains("/tracks/") {
            if includeOnlineTracks {
                json = [[
                    "type": "folder",
                    "title": "试听目录",
                    "hash": "preview",
                    "children": [
                        [
                            "type": "audio",
                            "title": DebugSimilarWorksFixture.resumeTrackTitle,
                            "hash": DebugSimilarWorksFixture.resumeTrackID,
                            "duration": 1942,
                            "mediaStreamUrl": "https://example.com/similar-01.mp3",
                            "mediaDownloadUrl": "https://example.com/similar-01.mp3"
                        ],
                        [
                            "type": "text",
                            "title": "01 雨夜书房 · 窗外细雨.vtt",
                            "hash": "similar-sub-1",
                            "mediaDownloadUrl": "https://example.com/similar-01.vtt"
                        ],
                        [
                            "type": "audio",
                            "title": "02 深夜壁炉与轻声耳语.mp3",
                            "hash": "similar-track-2",
                            "duration": 1840,
                            "mediaStreamUrl": "https://example.com/similar-02.mp3",
                            "mediaDownloadUrl": "https://example.com/similar-02.mp3"
                        ],
                        [
                            "type": "audio",
                            "title": "03 晚安呼吸放松.mp3",
                            "hash": "similar-track-3",
                            "duration": 1618,
                            "mediaStreamUrl": "https://example.com/similar-03.mp3",
                            "mediaDownloadUrl": "https://example.com/similar-03.mp3"
                        ],
                        [
                            "type": "folder",
                            "title": "特典音轨",
                            "hash": "similar-bonus",
                            "children": [
                                [
                                    "type": "audio",
                                    "title": "04 安静翻书声.mp3",
                                    "hash": "similar-track-4",
                                    "duration": 720,
                                    "mediaStreamUrl": "https://example.com/similar-04.mp3",
                                    "mediaDownloadUrl": "https://example.com/similar-04.mp3"
                                ]
                            ]
                        ]
                    ]
                ]]
            } else {
                json = [["type": "folder", "title": "试听目录", "hash": "preview", "children": []]]
            }
        } else if path.contains("/work/") {
            let id = Int(path.split(separator: "/").last ?? "") ?? DebugSimilarWorksFixture.workID
            var work = summary(id: id)
            work["dl_count"] = 1200
            if includeDetailTags {
                work["has_subtitle"] = true
                work["tags"] = DebugSimilarWorksFixture.detailTagObjects
                if let coverURL = DebugSimilarWorksFixture.detailCoverURL() {
                    work["mainCoverUrl"] = coverURL.absoluteString
                }
            }
            json = work
        } else {
            let empty = screen == "similar-empty"
            let source = Int(body["itemId"] as? String ?? "") ?? DebugSimilarWorksFixture.workID
            let works = empty ? [] : (0..<pageSize).map { summary(id: source + page * pageSize + $0) }
            json = ["works": works, "pagination": ["currentPage": page, "pageSize": pageSize, "totalCount": empty ? 0 : pageSize * 5]]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func summary(id: Int) -> [String: Any] {
        ["id": id, "title": "雨夜书房 · 安静的朗读与窗外雨声 \(id)", "name": "夜间电台",
         "duration": 5400, "rate_average_2dp": 4.8, "has_subtitle": id.isMultiple(of: 2),
         "tags": id.isMultiple(of: 2)
            ? [["id": 1, "name": "雨声"], ["id": 2, "name": "朗读"], ["id": 3, "name": "环境音"], ["id": 4, "name": "安静的夜晚"]]
            : [["id": 1, "name": "雨声"]],
         "vas": [["id": 1, "name": "轻声朗读"]]]
    }
}
#endif
