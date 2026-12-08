import Foundation
import KabeCore
import XCTest

final class SteamWorkshopServiceTests: XCTestCase {
    func testBrowseURLDefaultTrendingWithSceneFilter() throws {
        let url = try SteamWorkshopService.browseURL(
            for: SteamWorkshopQuery(searchText: "", typeFilter: .scene, sort: .trending, page: 2, trendDays: 7)
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = components.queryItems ?? []

        XCTAssertEqual(components.host, "steamcommunity.com")
        XCTAssertEqual(components.path, "/workshop/browse/")
        XCTAssertTrue(items.contains(URLQueryItem(name: "appid", value: "431960")))
        XCTAssertTrue(items.contains(URLQueryItem(name: "browsesort", value: "trend")))
        XCTAssertTrue(items.contains(URLQueryItem(name: "section", value: "readytouseitems")))
        XCTAssertTrue(items.contains(URLQueryItem(name: "p", value: "2")))
        XCTAssertTrue(items.contains(URLQueryItem(name: "days", value: "7")))
        XCTAssertTrue(items.contains(URLQueryItem(name: "requiredtags[]", value: "Scene")))
    }

    func testBrowseURLSwitchesToTextSearchWhenSearchTextPresent() throws {
        let url = try SteamWorkshopService.browseURL(
            for: SteamWorkshopQuery(searchText: "  cyberpunk  ", typeFilter: .web, sort: .mostSubscribed, page: 1)
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = components.queryItems ?? []

        XCTAssertTrue(items.contains(URLQueryItem(name: "browsesort", value: "textsearch")))
        XCTAssertTrue(items.contains(URLQueryItem(name: "searchtext", value: "cyberpunk")))
        XCTAssertTrue(items.contains(URLQueryItem(name: "requiredtags[]", value: "Web")))
        XCTAssertFalse(items.contains(where: { $0.name == "days" }))
    }

    func testParseBrowseHTMLWithNestedStringQueryDataAndCreatorLookup() throws {
        let queryDataObject: [String: Any] = [
            "queries": [
                [
                    "queryKey": ["workshop_browse", ["appid": 431960], 1],
                    "state": [
                        "data": [
                            "eresult": 1,
                            "current_page": 2,
                            "total_pages": 400,
                            "total_count": 12000,
                            "results": [
                                [
                                    "publishedfileid": "2090338071",
                                    "creator": "76561198000000001",
                                    "title": "Kimetsu no Yaiba Scene",
                                    "short_description": "Animated scene wallpaper",
                                    "preview_url": "https://images.steamusercontent.com/ugc/12345/ABC/",
                                    "file_size": "52428800",
                                    "tags": [
                                        ["tag": "Scene", "display_name": "Scene"],
                                        ["tag": "Anime", "display_name": "Anime"],
                                    ],
                                    "subscriptions": 98765,
                                    "favorited": 12345,
                                    "star_rating": 5,
                                    "time_updated": 1700000000,
                                ],
                                [
                                    "publishedfileid": "1081733658",
                                    "creator": "76561198000000002",
                                    "title": "Audio Visualizer Web",
                                    "short_description": "",
                                    "preview_url": "https://images.steamusercontent.com/ugc/67890/DEF/",
                                    "file_size": 1048576,
                                    "tags": [
                                        ["tag": "Web", "display_name": "Web"],
                                    ],
                                    "lifetime_subscriptions": 5000,
                                    "star_rating": 4,
                                ],
                            ],
                        ],
                    ],
                ],
                [
                    "queryKey": ["PlayerLinkDetails", "76561198000000001"],
                    "state": [
                        "data": [
                            "public_data": [
                                "persona_name": "Daikazoku",
                            ],
                        ],
                    ],
                ],
            ],
        ]
        let queryDataJSON = String(
            data: try JSONSerialization.data(withJSONObject: queryDataObject),
            encoding: .utf8
        )!
        let rootSSR: [String: Any] = [
            "route": "/workshop/browse",
            "renderContext": [
                "queryData": queryDataJSON,
            ],
        ]
        let rootSSRJSON = String(
            data: try JSONSerialization.data(withJSONObject: rootSSR),
            encoding: .utf8
        )!
        let html = """
        <!doctype html><html><body>
        <script type="application/json" id="valve-ssr-data">\(rootSSRJSON)</script>
        </body></html>
        """

        let page = try SteamWorkshopService.parseBrowseHTML(html)
        XCTAssertEqual(page.currentPage, 2)
        XCTAssertEqual(page.totalPages, 400)
        XCTAssertEqual(page.totalCount, 12000)
        XCTAssertEqual(page.items.count, 2)

        let first = page.items[0]
        XCTAssertEqual(first.id, "2090338071")
        XCTAssertEqual(first.title, "Kimetsu no Yaiba Scene")
        XCTAssertEqual(first.creatorName, "Daikazoku")
        XCTAssertEqual(first.wallpaperType, .scene)
        XCTAssertEqual(first.fileSizeBytes, 52_428_800)
        XCTAssertEqual(first.subscriptions, 98_765)
        XCTAssertEqual(first.starRating, 5)
        XCTAssertEqual(first.previewURL?.absoluteString, "https://images.steamusercontent.com/ugc/12345/ABC/")
        XCTAssertEqual(first.workshopWebURL.absoluteString, "https://steamcommunity.com/sharedfiles/filedetails/?id=2090338071")

        let second = page.items[1]
        XCTAssertEqual(second.id, "1081733658")
        XCTAssertNil(second.creatorName)
        XCTAssertEqual(second.wallpaperType, .web)
        XCTAssertEqual(second.fileSizeBytes, 1_048_576)
        XCTAssertEqual(second.subscriptions, 5000)
    }

    func testParseBrowseHTMLThrowsOnMissingPayload() {
        XCTAssertThrowsError(try SteamWorkshopService.parseBrowseHTML("<html><body>No SSR</body></html>")) { error in
            XCTAssertEqual(error as? SteamWorkshopError, .missingSSRPayload)
        }
    }

    func testDefaultWorkshopRootsIncludesKabeWorkshopsDirectory() {
        let fakeHome = URL(fileURLWithPath: "/tmp/kabe-test-home", isDirectory: true)
        let roots = WorkshopScanner.defaultWorkshopRoots(homeDirectory: fakeHome)
        XCTAssertEqual(
            roots.first?.standardizedFileURL,
            URL(fileURLWithPath: "/tmp/kabe-test-home/Library/Application Support/Kabe/Workshops", isDirectory: true).standardizedFileURL
        )
    }
}
