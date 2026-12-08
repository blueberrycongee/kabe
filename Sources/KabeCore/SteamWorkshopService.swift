import Foundation

public enum SteamWorkshopSort: String, CaseIterable, Identifiable, Sendable {
    case trending = "trend"
    case mostSubscribed = "totaluniquesubscribers"
    case mostRecent = "mostrecent"
    case topRated = "toprated"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .trending: return "热门趋势"
        case .mostSubscribed: return "最多订阅"
        case .mostRecent: return "最新发布"
        case .topRated: return "评分最高"
        }
    }
}

public enum SteamWorkshopTypeFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case scene
    case web
    case video

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .all: return "全部"
        case .scene: return "场景"
        case .web: return "网页"
        case .video: return "视频"
        }
    }

    public var steamTag: String? {
        switch self {
        case .all: return nil
        case .scene: return "Scene"
        case .web: return "Web"
        case .video: return "Video"
        }
    }
}

public struct SteamWorkshopQuery: Sendable, Equatable {
    public var searchText: String
    public var typeFilter: SteamWorkshopTypeFilter
    public var sort: SteamWorkshopSort
    public var page: Int
    public var trendDays: Int

    public init(
        searchText: String = "",
        typeFilter: SteamWorkshopTypeFilter = .all,
        sort: SteamWorkshopSort = .trending,
        page: Int = 1,
        trendDays: Int = 7
    ) {
        self.searchText = searchText
        self.typeFilter = typeFilter
        self.sort = sort
        self.page = max(1, page)
        self.trendDays = max(1, trendDays)
    }
}

public struct SteamWorkshopCatalogItem: Identifiable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var shortDescription: String
    public var creatorSteamID: String?
    public var creatorName: String?
    public var previewURL: URL?
    public var fileSizeBytes: UInt64
    public var wallpaperType: WallpaperType
    public var tags: [String]
    public var subscriptions: Int
    public var favorited: Int
    public var starRating: Int
    public var timeUpdated: Date?

    public var workshopWebURL: URL {
        URL(string: "https://steamcommunity.com/sharedfiles/filedetails/?id=\(id)")!
    }

    public init(
        id: String,
        title: String,
        shortDescription: String = "",
        creatorSteamID: String? = nil,
        creatorName: String? = nil,
        previewURL: URL? = nil,
        fileSizeBytes: UInt64 = 0,
        wallpaperType: WallpaperType = .unknown,
        tags: [String] = [],
        subscriptions: Int = 0,
        favorited: Int = 0,
        starRating: Int = 0,
        timeUpdated: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.shortDescription = shortDescription
        self.creatorSteamID = creatorSteamID
        self.creatorName = creatorName
        self.previewURL = previewURL
        self.fileSizeBytes = fileSizeBytes
        self.wallpaperType = wallpaperType
        self.tags = tags
        self.subscriptions = subscriptions
        self.favorited = favorited
        self.starRating = starRating
        self.timeUpdated = timeUpdated
    }
}

public struct SteamWorkshopPage: Sendable, Equatable {
    public var currentPage: Int
    public var totalPages: Int
    public var totalCount: Int
    public var items: [SteamWorkshopCatalogItem]

    public init(
        currentPage: Int,
        totalPages: Int,
        totalCount: Int,
        items: [SteamWorkshopCatalogItem]
    ) {
        self.currentPage = max(1, currentPage)
        self.totalPages = max(1, totalPages)
        self.totalCount = max(0, totalCount)
        self.items = items
    }
}

public enum SteamWorkshopError: Error, LocalizedError, Equatable {
    case invalidURL
    case httpError(Int)
    case missingSSRPayload
    case invalidSSRPayload
    case missingBrowseResults

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "无法构建 Steam 创意工坊请求地址"
        case .httpError(let status):
            return "Steam 创意工坊返回异常状态码 (\(status))"
        case .missingSSRPayload:
            return "未在 Steam 创意工坊页面中找到数据载荷"
        case .invalidSSRPayload:
            return "无法解析 Steam 创意工坊返回的数据"
        case .missingBrowseResults:
            return "Steam 创意工坊未返回壁纸列表数据"
        }
    }
}

public struct SteamWorkshopService: Sendable {
    public static let wallpaperEngineAppID = "431960"

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public static func browseURL(for query: SteamWorkshopQuery) throws -> URL {
        var components = URLComponents(string: "https://steamcommunity.com/workshop/browse/")
        let trimmedSearch = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSort = trimmedSearch.isEmpty ? query.sort.rawValue : "textsearch"

        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "appid", value: wallpaperEngineAppID),
            URLQueryItem(name: "browsesort", value: effectiveSort),
            URLQueryItem(name: "section", value: "readytouseitems"),
            URLQueryItem(name: "p", value: String(max(1, query.page))),
        ]

        if effectiveSort == SteamWorkshopSort.trending.rawValue {
            queryItems.append(URLQueryItem(name: "days", value: String(max(1, query.trendDays))))
        }

        if !trimmedSearch.isEmpty {
            queryItems.append(URLQueryItem(name: "searchtext", value: trimmedSearch))
        }

        if let tag = query.typeFilter.steamTag {
            queryItems.append(URLQueryItem(name: "requiredtags[]", value: tag))
        }

        components?.queryItems = queryItems
        guard let url = components?.url else {
            throw SteamWorkshopError.invalidURL
        }
        return url
    }

    public func fetchPage(_ query: SteamWorkshopQuery) async throws -> SteamWorkshopPage {
        let url = try Self.browseURL(for: query)
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue(
            "wants_mature_content=1; birthtime=631152001; lastagecheckage=1-0-1990",
            forHTTPHeaderField: "Cookie"
        )
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SteamWorkshopError.httpError(http.statusCode)
        }
        let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return try Self.parseBrowseHTML(html)
    }

    public static func parseBrowseHTML(_ html: String) throws -> SteamWorkshopPage {
        guard let jsonPayload = extractValveSSRJSON(from: html) else {
            throw SteamWorkshopError.missingSSRPayload
        }
        guard let jsonData = jsonPayload.data(using: .utf8),
              let rootObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw SteamWorkshopError.invalidSSRPayload
        }

        guard let queries = extractQueriesArray(from: rootObject) else {
            throw SteamWorkshopError.invalidSSRPayload
        }

        // Build SteamID -> persona_name lookup table from PlayerLinkDetails queries.
        var creatorNames: [String: String] = [:]
        for query in queries {
            guard let queryKey = query["queryKey"] as? [Any],
                  queryKey.count >= 2,
                  let keyName = queryKey[0] as? String,
                  keyName == "PlayerLinkDetails",
                  let steamID = queryKey[1] as? String,
                  let state = query["state"] as? [String: Any],
                  let data = state["data"] as? [String: Any],
                  let publicData = data["public_data"] as? [String: Any],
                  let personaName = publicData["persona_name"] as? String,
                  !personaName.isEmpty else {
                continue
            }
            creatorNames[steamID] = personaName
        }

        guard let browseData = queries.compactMap({ query -> [String: Any]? in
            guard let queryKey = query["queryKey"] as? [Any],
                  let keyName = queryKey.first as? String,
                  keyName == "workshop_browse",
                  let state = query["state"] as? [String: Any],
                  let data = state["data"] as? [String: Any] else {
                return nil
            }
            return data
        }).first else {
            throw SteamWorkshopError.missingBrowseResults
        }

        let currentPage = intValue(browseData["current_page"]) ?? 1
        let totalPages = intValue(browseData["total_pages"]) ?? 1
        let totalCount = intValue(browseData["total_count"]) ?? 0
        let rawResults = browseData["results"] as? [[String: Any]] ?? []

        let items: [SteamWorkshopCatalogItem] = rawResults.compactMap { entry in
            guard let id = stringValue(entry["publishedfileid"]), !id.isEmpty else {
                return nil
            }
            let rawTitle = (entry["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? "Workshop #\(id)" : rawTitle
            let shortDescription = (entry["short_description"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let creatorID = stringValue(entry["creator"])
            let creatorName = creatorID.flatMap { creatorNames[$0] }
            let previewURL: URL? = (entry["preview_url"] as? String)
                .flatMap { trimmed -> URL? in
                    let clean = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
                    return clean.isEmpty ? nil : URL(string: clean)
                }
            let fileSizeBytes = uint64Value(entry["file_size"]) ?? 0
            let rawTags = entry["tags"] as? [[String: Any]] ?? []
            let tags: [String] = rawTags.compactMap { tagEntry in
                let display = (tagEntry["display_name"] as? String) ?? (tagEntry["tag"] as? String)
                let cleaned = display?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (cleaned?.isEmpty == false) ? cleaned : nil
            }
            let wallpaperType = inferWallpaperType(from: tags)
            let subscriptions = intValue(entry["subscriptions"]) ?? intValue(entry["lifetime_subscriptions"]) ?? 0
            let favorited = intValue(entry["favorited"]) ?? intValue(entry["lifetime_favorited"]) ?? 0
            let starRating = intValue(entry["star_rating"]) ?? 0
            let timeUpdated: Date? = intValue(entry["time_updated"]).map { Date(timeIntervalSince1970: TimeInterval($0)) }

            return SteamWorkshopCatalogItem(
                id: id,
                title: title,
                shortDescription: shortDescription,
                creatorSteamID: creatorID,
                creatorName: creatorName,
                previewURL: previewURL,
                fileSizeBytes: fileSizeBytes,
                wallpaperType: wallpaperType,
                tags: tags,
                subscriptions: subscriptions,
                favorited: favorited,
                starRating: starRating,
                timeUpdated: timeUpdated
            )
        }

        return SteamWorkshopPage(
            currentPage: currentPage,
            totalPages: totalPages,
            totalCount: totalCount,
            items: items
        )
    }

    public static func inferWallpaperType(from tags: [String]) -> WallpaperType {
        for tag in tags {
            switch tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "scene": return .scene
            case "web": return .web
            case "video": return .video
            case "application": return .application
            default: continue
            }
        }
        return .unknown
    }

    private static func extractValveSSRJSON(from html: String) -> String? {
        let marker = #"id="valve-ssr-data""#
        guard let markerRange = html.range(of: marker) else {
            return nil
        }
        guard let openTagEnd = html.range(of: ">", range: markerRange.upperBound..<html.endIndex) else {
            return nil
        }
        guard let closeTagStart = html.range(of: "</script>", options: .caseInsensitive, range: openTagEnd.upperBound..<html.endIndex) else {
            return nil
        }
        let content = html[openTagEnd.upperBound..<closeTagStart.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return content.isEmpty ? nil : content
    }

    private static func extractQueriesArray(from rootObject: [String: Any]) -> [[String: Any]]? {
        guard let renderContext = rootObject["renderContext"] as? [String: Any] else {
            return nil
        }
        if let queryDataDict = renderContext["queryData"] as? [String: Any] {
            return queryDataDict["queries"] as? [[String: Any]]
        }
        if let queryDataString = renderContext["queryData"] as? String,
           let nestedData = queryDataString.data(using: .utf8),
           let queryDataDict = try? JSONSerialization.jsonObject(with: nestedData) as? [String: Any] {
            return queryDataDict["queries"] as? [[String: Any]]
        }
        return nil
    }

    private static func stringValue(_ raw: Any?) -> String? {
        if let str = raw as? String { return str }
        if let num = raw as? NSNumber { return num.stringValue }
        return nil
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int { return intVal }
        if let num = raw as? NSNumber { return num.intValue }
        if let str = raw as? String { return Int(str) }
        return nil
    }

    private static func uint64Value(_ raw: Any?) -> UInt64? {
        if let val = raw as? UInt64 { return val }
        if let intVal = raw as? Int, intVal >= 0 { return UInt64(intVal) }
        if let num = raw as? NSNumber, num.int64Value >= 0 { return num.uint64Value }
        if let str = raw as? String { return UInt64(str) }
        return nil
    }
}
