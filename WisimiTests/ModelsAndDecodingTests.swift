import CoreGraphics
import Foundation
import Testing
@testable import Wisimi

@Suite("Models and Decoding")
@MainActor
struct ModelsAndDecodingTests {
    @Test(arguments: [
        [240, 180], [537, 403], [241, 180], [240, 181]
    ])
    func onlineCoverSelection(pixels: [Int]) throws {
        let json = #"{"id":1712782,"title":"Work","name":"Circle","has_subtitle":false,"thumbnailCoverUrl":"https://example.org/cover?type=240x240","mainCoverUrl":"https://example.org/cover?type=main","tags":[],"vas":[]}"#
        let work = try JSONDecoder().decode(WorkSummary.self, from: Data(json.utf8)).presentation
        let thumbnail = "https://example.org/cover?type=240x240"
        let main = "https://example.org/cover?type=main"
        let urls = work.catalogCoverURLs(pixelSize: CGSize(width: pixels[0], height: pixels[1]))
        #expect(work.coverURL?.absoluteString == thumbnail)
        #expect(urls.map(\.absoluteString) == (pixels == [240, 180] ? [thumbnail] : [main, thumbnail]))
    }

    @Test(arguments: [nil, "file:///bad.jpg", "https://example.org/cover"] as [String?])
    func onlineCoverSelectionWhenMainIsUnavailable(main: String?) throws {
        var json: [String: Any] = [
            "id": 1, "title": "Work", "name": "Circle", "has_subtitle": false,
            "thumbnailCoverUrl": "https://example.org/cover", "tags": [], "vas": []
        ]
        json["mainCoverUrl"] = main
        let work = try JSONDecoder().decode(WorkSummary.self, from: JSONSerialization.data(withJSONObject: json)).presentation
        #expect(work.catalogCoverURLs(pixelSize: CGSize(width: 537, height: 403)).map(\.absoluteString) == ["https://example.org/cover"])
    }

    @Test func decodeModels() throws {
        let decoder = JSONDecoder()
        let list = #"{"works":[{"id":1,"title":"Work","name":"Circle","duration":90,"rate_average_2dp":4.8,"has_subtitle":true,"thumbnailCoverUrl":"https://example.com/a.jpg","tags":[{"id":1,"name":"耳かき"}],"vas":[{"id":"va","name":"声优"}]}],"pagination":{"currentPage":1,"pageSize":20,"totalCount":42}}"#
        let playlistWorks = #"{"works":[{"id":1172778,"title":"Work","name":"Circle","duration":11539,"rate_average_2dp":4.85,"has_subtitle":false,"thumbnailCoverUrl":"https://example.com/cover.jpg","tags":[{"id":68,"name":"淫语"}],"vas":[{"id":"va","name":"天知遥"}]}],"pagination":{"page":1,"pageSize":12,"totalCount":1}}"#
        let playlists = #"{"playlists":[{"id":"playlist-id","name":"Playlist","privacy":0,"description":"probe","works_count":1,"exist":true}],"pagination":{"page":1,"pageSize":12,"totalCount":1}}"#
        let detail = #"{"id":1,"title":"Work","name":"Circle","duration":90,"dl_count":2,"rate_average_2dp":4.8,"has_subtitle":true,"mainCoverUrl":"https://example.com/a.jpg","progress":"marked","tags":[{"id":1,"name":"耳かき"}],"vas":[{"id":"va","name":"声优"}]}"#
        let tracks = #"[{"type":"folder","title":"root","children":[{"type":"audio","title":"01.mp3","hash":"1/1","duration":12.4,"mediaDownloadUrl":"https://example.com/01.mp3"},{"type":"text","title":"01.vtt","mediaDownloadUrl":"https://example.com/01.vtt"},{"type":"image","title":"cover.jpg","mediaDownloadUrl":"https://example.com/cover.jpg"}]}]"#

        let worksResponse = try decoder.decode(WorksResponse.self, from: Data(list.utf8))
        #expect(worksResponse.works.count == 1)
        #expect(worksResponse.pagination.totalPages == 3)

        let playlistWorksResponse = try decoder.decode(WorksResponse.self, from: Data(playlistWorks.utf8))
        #expect(playlistWorksResponse.pagination.currentPage == 1)
        #expect(playlistWorksResponse.works.first?.id == 1172778)

        let playlistsResponse = try decoder.decode(PlaylistsResponse.self, from: Data(playlists.utf8))
        #expect(playlistsResponse.playlists.first?.exist == true)
        #expect(playlistsResponse.playlists.first?.worksCount == 1)
        let liked = PlaylistSummary(id: "liked", name: "__SYS_PLAYLIST_LIKED", privacy: 0, description: "", worksCount: 0)
        let marked = PlaylistSummary(id: "marked", name: "__SYS_PLAYLIST_MARKED", privacy: 0, description: "", worksCount: 0)
        let custom = PlaylistSummary(id: "custom", name: "自定义", privacy: 0, description: "", worksCount: 0)
        #expect(liked.displayName == "我喜欢的" && liked.isSystemPreserved && liked.systemImage == "lock.fill")
        #expect(marked.displayName == "我标记的" && marked.isSystemPreserved && marked.systemImage == "lock.fill")
        #expect(!custom.isSystemPreserved && custom.systemImage == nil)

        let decodedDetail = try decoder.decode(WorkDetail.self, from: Data(detail.utf8))
        #expect(decodedDetail.tags.first?.name == "耳かき")
        #expect(decodedDetail.progress == .marked)

        let decodedTracks = try decoder.decode([TrackNode].self, from: Data(tracks.utf8))
        #expect(decodedTracks.defaultDirectoryPath.first?.children?.playableTracks.count == 1)
        #expect(decodedTracks.defaultDirectoryPath.first?.children?.first?.isAudio == true)
        #expect(decodedTracks.defaultDirectoryPath.first?.children?[1].isSubtitle == true)
        #expect(decodedTracks.defaultDirectoryPath.first?.children?[2].isImage == true)
        #expect(decodedTracks.defaultDirectoryPath.first?.children?[2].imagePreviewURL?.absoluteString == "https://example.com/cover.jpg")

        let imageVariantsJSON = #"[{"type":"image","title":"missing.png","hash":"img-none"},{"type":"image","title":"both.png","hash":"img-both","mediaStreamUrl":"https://example.com/stream.png","mediaDownloadUrl":"https://example.com/download.png"}]"#
        let imageVariants = try decoder.decode([TrackNode].self, from: Data(imageVariantsJSON.utf8))
        #expect(imageVariants[0].isImage && imageVariants[0].imagePreviewURL == nil)
        #expect(imageVariants[1].isImage && imageVariants[1].imagePreviewURL?.absoluteString == "https://example.com/stream.png")
    }

    @Test func videoTracks() throws {
        let json = #"[{"type":"audio","title":"01.mp3","hash":"a","mediaStreamUrl":"https://example.com/a.mp3"},{"type":"other","title":"02.MP4","hash":"v","mediaDownloadUrl":"https://example.com/v.mp4"},{"type":"video","title":"03.movie","hash":"v2","mediaStreamUrl":"https://example.com/stream","mediaDownloadUrl":"https://example.com/download"},{"type":"audio","title":"04.mp4","hash":"v3","mediaStreamUrl":"https://example.com/v3.mp4"},{"type":"text","title":"02.vtt","hash":"s","mediaDownloadUrl":"https://example.com/02.vtt"},{"type":"image","title":"cover.jpg","hash":"i","mediaDownloadUrl":"https://example.com/cover.jpg"},{"type":"video","title":"missing.mp4","hash":"missing"},{"type":"folder","title":"folder.mp4","hash":"folder"}]"#
        let tracks = try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8))
        #expect(tracks.playableTracks.map(\.id) == ["a", "v", "v2", "v3"])
        #expect(tracks[1].isVideo && tracks[1].playbackURL?.absoluteString == "https://example.com/v.mp4")
        #expect(tracks[2].isVideo && tracks[2].playbackURL?.absoluteString == "https://example.com/stream")
        #expect(tracks[3].isVideo && !tracks[3].isAudio)
        #expect(tracks[4].playbackURL == nil && tracks[5].imagePreviewURL != nil)
        #expect(tracks[6].isVideo && tracks[6].playbackURL == nil)
        #expect(!tracks[7].isVideo && !tracks[7].isPlayable)
    }

    @Test func authResponseDecoding() throws {
        let json = #"{"token":"abc","user":{"name":"demo","loggedIn":true,"recommenderUuid":"uuid"}}"#
        let auth = try JSONDecoder().decode(AuthResponse.self, from: Data(json.utf8))
        #expect(auth.token == "abc")
        #expect(auth.user?.recommenderUuid == "uuid")
    }

    @Test func asmrClientURLsAndRequests() throws {
        func queryItems(in url: URL) -> [String: String] {
            Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map {
                ($0.name, $0.value ?? "")
            })
        }

        let client = ASMRClient()
        #expect(try queryItems(in: client.reviewURL(page: 1, filter: .default)) == [
            "page": "1", "filter": "marked", "order": "updated_at", "sort": "desc"
        ])
        #expect(try queryItems(in: client.playlistsURL(page: 1, pageSize: 20)) == [
            "page": "1", "pageSize": "20", "filterBy": "all"
        ])
        #expect(try queryItems(in: client.playlistWorksURL(id: "playlist-id", page: 2, pageSize: 12)) == [
            "id": "playlist-id", "page": "2", "pageSize": "12"
        ])
        #expect(try queryItems(in: client.playlistStatusURL(workID: 1172778, page: 1, pageSize: 12)) == [
            "workID": "1172778", "page": "1", "pageSize": "12", "version": "2"
        ])

        let listenedRating = ReviewFilter(status: .listened, order: .userRating, sort: .ascending)
        #expect(try queryItems(in: client.reviewURL(page: 3, filter: listenedRating))["filter"] == "listened")
        #expect(try queryItems(in: client.reviewURL(page: 3, filter: listenedRating))["order"] == "userRating")
        #expect(try queryItems(in: client.reviewURL(page: 3, filter: listenedRating))["sort"] == "asc")

        let nsfw = ReviewFilter(order: .nsfw, sort: .descending)
        #expect(try queryItems(in: client.reviewURL(page: 1, filter: nsfw))["order"] == "nsfw")
        #expect(try queryItems(in: client.reviewURL(page: 1, filter: nsfw))["sort"] == "desc")

        let productURL = try DLsiteMetadataClient.productURL(for: "RJ01649840")
        #expect(productURL.absoluteString == "https://www.dlsite.com/maniax/api/=/product.json?workno=RJ01649840")
        let ajaxURL = try DLsiteMetadataClient.ajaxURL(for: "RJ01649840")
        #expect(ajaxURL.absoluteString == "https://www.dlsite.com/maniax/product/info/ajax?product_id=RJ01649840")

        let markData = try JSONEncoder().encode(MarkWorkRequest(workID: 1542155, progress: "marked"))
        let markJSON = try #require(try JSONSerialization.jsonObject(with: markData) as? [String: Any])
        #expect(markJSON["work_id"] as? Int == 1542155)
        #expect(markJSON["progress"] as? String == "marked")
        #expect(markJSON["rating"] is NSNull)
        #expect(markJSON["review_text"] is NSNull)

        let playlistData = try JSONEncoder().encode(PlaylistWorksRequest(id: "playlist-id", works: [1172778]))
        let playlistJSON = try #require(try JSONSerialization.jsonObject(with: playlistData) as? [String: Any])
        #expect(playlistJSON["id"] as? String == "playlist-id")
        #expect(playlistJSON["works"] as? [Int] == [1172778])
    }

    @Test func worksFilterContextAndNavigation() {
        #expect(WorksFilterContext.resolve(isSearchActive: true, mode: .favorites) == .works)
        #expect(WorksFilterContext.resolve(isSearchActive: true, mode: .playlists) == .works)
        #expect(WorksFilterContext.resolve(isSearchActive: false, mode: .favorites) == .favorites)
        #expect(WorksFilterContext.resolve(isSearchActive: false, mode: .playlists) == .playlists)
        #expect(WorksFilterContext.resolve(isSearchActive: false, mode: .latest) == .works)
        #expect(WorksFilterContext.resolve(isSearchActive: false, mode: .popular) == .curated)
        #expect(WorksFilterContext.resolve(isSearchActive: false, mode: .recommended) == .curated)

        let online = WorkReference.asmrOne(1)
        let local = WorkReference.local(UUID())
        #expect(WorksRoute.replacingPlayer(withDetail: online, in: [.player]) == [.detail(online)])
        #expect(WorksRoute.replacingPlayer(withDetail: online, in: [.detail(online), .player]) == [.detail(online)])
        #expect(WorksRoute.replacingPlayer(withDetail: local, in: [.detail(online), .player]) == [.detail(online), .detail(local)])

        #expect(!WorksRoute.showsMiniPlayer(hasCurrentTrack: false, path: []))
        #expect(!WorksRoute.showsMiniPlayer(hasCurrentTrack: false, path: [.detail(online)]))
        #expect(WorksRoute.showsMiniPlayer(hasCurrentTrack: true, path: []))
        #expect(WorksRoute.showsMiniPlayer(hasCurrentTrack: true, path: [.detail(online)]))
        #expect(!WorksRoute.showsMiniPlayer(hasCurrentTrack: true, path: [.player]))
        #expect(!WorksRoute.showsMiniPlayer(hasCurrentTrack: true, path: [.detail(online), .player]))
    }

    @Test func srtSubtitleRecognitionAndMatchingPriority() throws {
        let json = #"[{"type":"audio","title":"01.mp3","hash":"a1","mediaDownloadUrl":"https://example.com/01.mp3"},{"type":"text","title":"01.srt","hash":"s1","mediaDownloadUrl":"https://example.com/01.srt"},{"type":"audio","title":"02.mp3","hash":"a2","mediaDownloadUrl":"https://example.com/02.mp3"},{"type":"text","title":"02.srt","hash":"s2","mediaDownloadUrl":"https://example.com/02.srt"},{"type":"text","title":"02.vtt","hash":"v2","mediaDownloadUrl":"https://example.com/02.vtt"}]"#
        let nodes = try JSONDecoder().decode([TrackNode].self, from: Data(json.utf8))
        #expect(nodes[1].isSubtitle)
        #expect(nodes[1].isReadableText)
        #expect(nodes.matchingSubtitle(for: nodes[0])?.id == "s1")
        #expect(nodes.matchingSubtitle(for: nodes[2])?.id == "v2")
    }

    @Test func onlineWorksDeduplicateNameItemIDsAndTrimNames() throws {
        let decoder = JSONDecoder()
        let summaryJSON = #"{"id":42,"title":"Work","name":"  Circle \n","has_subtitle":false,"tags":[{"id":1,"name":"  耳かき \n"},{"id":1,"name":"重复整数ID"},{"id":"1","name":"重复字符串ID"},{"id":2,"name":"   \n "},{"id":3,"name":"  助眠  "}],"vas":[{"id":"va-1","name":"  声优A  "},{"id":"va-1","name":"声优A重复"},{"id":"va-2","name":"\t\n"},{"id":99,"name":"声优B"}]}"#
        let detailJSON = #"{"id":42,"title":"Work","name":"Circle","dl_count":10,"has_subtitle":true,"tags":[{"id":1,"name":"  耳かき  "},{"id":1,"name":"重复标签"},{"id":2,"name":"  "}],"vas":[{"id":"va-1","name":"  声优A  "},{"id":"va-1","name":"声优A重复"}]}"#

        let summary = try decoder.decode(WorkSummary.self, from: Data(summaryJSON.utf8))
        #expect(summary.tags == [
            NameItem(id: FlexibleID("1"), name: "耳かき"),
            NameItem(id: FlexibleID("3"), name: "助眠")
        ])
        #expect(summary.vas == [
            NameItem(id: FlexibleID("va-1"), name: "声优A"),
            NameItem(id: FlexibleID("99"), name: "声优B")
        ])

        let detail = try decoder.decode(WorkDetail.self, from: Data(detailJSON.utf8))
        #expect(detail.tags == [NameItem(id: FlexibleID("1"), name: "耳かき")])
        #expect(detail.vas == [NameItem(id: FlexibleID("va-1"), name: "声优A")])
    }
}
