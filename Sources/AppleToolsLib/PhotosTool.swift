import Foundation
import Photos

public struct PhotosTool: ProbeTool {
    public let definition = ToolDefinition(
        name: "photos",
        description: "Access the Apple Photos library. Actions: 'albums' (list your own and shared albums), 'search' (find photos by keyword, date, or album), 'fetch' (export a photo into the local output dir; returns its path), 'import' (add image or video files to the library; returns their new ids).",
        parameters: ParameterSchema(
            type_: "object",
            properties: [
                "action": PropertySchema(type_: "string", description: "albums, search, fetch, or import"),
                "query": PropertySchema(type_: "string", description: "Search keyword — matches ML-recognized content (car, dog, beach), people, and filenames (for search). Each result is tagged `matched: person|content|filename`.",
                    summary: "Keyword matched against ML content, people, filenames", actions: ["search"]),
                "person": PropertySchema(type_: "string", description: "Restrict results to photos OF a recognized person by name (e.g. 'Sandy Ford'). Uses Photos face recognition. Results are tagged `matched: person` (for search)",
                    summary: "Photos of a recognized person by name", actions: ["search"]),
                "match": PropertySchema(type_: "string", description: "Constrain match type for --query: people | content | filename | text. 'text' matches words Photos read inside the image (signs, receipts, labels; macOS 27+); other searches report `text_match_count` instead of mixing these in. With 'people' and no --query/--person, lists recognized people in the library (for search)",
                    summary: "Constrain match type: people | content | filename | text", actions: ["search"]),
                "album": PropertySchema(type_: "string", description: "Album name to filter by (for search)",
                    summary: "Album name to filter by", actions: ["search"]),
                "start": PropertySchema(type_: "string", description: "Start date, ISO 8601 e.g. 2026-01-15 (for search)",
                    summary: "Start date, ISO 8601 (e.g. 2026-01-15)", actions: ["search"]),
                "end": PropertySchema(type_: "string", description: "End date, ISO 8601 (for search)",
                    summary: "End date, ISO 8601", actions: ["search"]),
                "limit": PropertySchema(type_: "integer", description: "Max results to return (for search, default 20)",
                    summary: "Max results (default 20)", actions: ["search"]),
                "id": PropertySchema(type_: "string", description: "Photo local identifier from search results (for fetch)",
                    summary: "Photo local identifier from search results", actions: ["fetch"]),
                "full_resolution": PropertySchema(type_: "boolean", description: "Export at full resolution instead of LLM-optimized size (for fetch, default false)",
                    summary: "Export at full resolution (default false)", actions: ["fetch"]),
                "path": PropertySchema(
                    type_: "array",
                    description: "Image or video file paths to add to the library; '~' is expanded. Files are copied, not moved (for import)",
                    items: ItemsSchema(type_: "string"),
                    summary: "Image/video file paths to import", actions: ["import"]
                ),
            ],
            required: ["action"]
        ),
        cliSummary: "Search the Apple Photos library, export photos, and import files into it.",
        actions: [
            ActionHelp(name: "albums", summary: "List your own and shared albums",
                example: "apple-tools photos albums"),
            ActionHelp(name: "search", summary: "Find photos by keyword, date, person, or album",
                example: "apple-tools photos search [--query <text>] [--person <name>] [--album <name>] [--start <d>] [--end <d>] [--match <type>] [--limit <n>]"),
            ActionHelp(name: "fetch", summary: "Export a photo into the output dir; returns its path",
                example: "apple-tools photos fetch --id <id> [--full_resolution]", required: ["id"]),
            ActionHelp(name: "import", summary: "Add image or video files to the library",
                example: "apple-tools photos import --path <file> [--path <file>...]", required: ["path"]),
        ]
    )

    public let host: ToolHost

    public let accessPolicy: ToolAccessPolicy = .perAction([
        "albums": .read,
        "search": .read,
        "fetch":  .read,
        "import": .readWrite,
    ])

    public init(host: ToolHost) {
        self.host = host
    }

    public func handle(params: [String: AnyCodable]?) -> (result: String, isError: Bool) {
        guard PhotosIntegration.requestAccess() else {
            return ("Photos access denied. Grant permission in System Settings → Privacy & Security → Photos.", true)
        }

        guard let action = params?["action"]?.value as? String else {
            return ("missing required parameter: action", true)
        }

        switch action {
        case "albums":
            return listAlbums()
        case "search":
            let query = params?["query"]?.value as? String
            let person = params?["person"]?.value as? String
            let match = (params?["match"]?.value as? String)?.lowercased()
            let album = params?["album"]?.value as? String
            let startDate = params?["start"]?.value as? String
            let endDate = params?["end"]?.value as? String
            let limit = params?["limit"]?.value as? Int ?? 20
            return search(query: query, person: person, match: match, album: album, startDate: startDate, endDate: endDate, limit: limit)
        case "fetch":
            guard let id = params?["id"]?.value as? String, !id.isEmpty else {
                return ("missing required parameter: id", true)
            }
            let fullRes = params?["full_resolution"]?.value as? Bool ?? false
            return fetch(id: id, fullResolution: fullRes)
        case "import":
            let paths = (params?["path"]?.value as? [Any])?.compactMap { $0 as? String }
                ?? (params?["path"]?.value as? String).map { [$0] } ?? []
            guard !paths.isEmpty else { return ("missing required parameter: path", true) }
            return importFiles(paths)
        default:
            return ("unknown action: \(action) (use albums, search, fetch, or import)", true)
        }
    }

    public func preflight() -> (ok: Bool, message: String) {
        return PhotosIntegration.preflight()
    }

    public func degradations() -> [String] {
        return PhotosIntegration.contentSearchDegradation().map { [$0] } ?? []
    }

    // MARK: - Search

    private func search(query: String?, person: String?, match: String?, album: String?, startDate: String?, endDate: String?, limit: Int) -> (String, Bool) {
        // Explicit people-listing request: `--match people` with nothing to search for.
        let personName = person ?? (match == "people" ? query : nil)
        if match == "people" && (personName?.isEmpty ?? true) {
            return listPeople()
        }

        // Person-restricted search (`--person NAME` or `--match people --query NAME`).
        if let name = personName, !name.isEmpty {
            return searchByPerson(name: name, startDate: startDate, endDate: endDate, limit: limit)
        }

        if let albumName = album {
            return searchInAlbum(albumName: albumName, query: query, startDate: startDate, endDate: endDate, limit: limit)
        }

        // PSI (ML-label) search first when there's a keyword — unless the caller
        // constrained matching to filenames.
        if let query = query, !query.isEmpty, match != "filename" {
            // Validate dates before touching PSI so format errors come back quickly.
            var startDateObj: Date?
            var endDateObj: Date?
            if let startStr = startDate {
                guard let d = PhotosIntegration.parseDate(startStr) else {
                    return ("invalid start format (use ISO 8601, e.g. 2026-01-15 or 2026-01-15T09:00:00Z)", true)
                }
                startDateObj = d
            }
            if let endStr = endDate {
                guard let d = PhotosIntegration.parseEndDate(endStr) else {
                    return ("invalid end format", true)
                }
                endDateObj = d
            }

            if match == "text" {
                return searchText(query: query, start: startDateObj, end: endDateObj, limit: limit)
            }
            let hint = textMatchHint(query: query, start: startDateObj, end: endDateObj)

            switch PhotosIntegration.searchByContentLabels(query: query, start: startDateObj, end: endDateObj, limit: limit) {
            case .matched(let psi):
                var results: [[String: Any]] = []
                psi.assets.enumerateObjects { asset, _, stop in
                    if results.count >= limit {
                        stop.pointee = true
                        return
                    }
                    results.append(self.assetMetadata(asset, matched: "content"))
                }
                let response: [String: Any] = [
                    "count": results.count,
                    "matched_labels": Array(psi.matchedLabels.prefix(5)),
                    "search_method": "ml_labels",
                    "photos": results,
                ].merging(hint) { a, _ in a }
                return (withPeople(response), false)

            case .unavailable(let reason):
                // Never quietly downgrade to filename matching here: it returns
                // a plausible-looking empty result that reads as "you have no
                // photos of X" when we simply could not look.
                return ("photo content search is unavailable: \(reason)", true)

            case .noMatch:
                // Index worked and genuinely matched nothing. If the caller
                // pinned matching to ML content, report the honest empty rather
                // than falling through to unrelated filename hits.
                if match == "content" {
                    let response: [String: Any] = [
                        "count": 0,
                        "matched_labels": [],
                        "search_method": "ml_labels",
                        "photos": [],
                    ].merging(hint) { a, _ in a }
                    return (jsonEncode(response), false)
                }
                return searchViaPhotoKit(query: query, startDate: startDate, endDate: endDate, limit: limit, extra: hint)
            }
        }

        return searchViaPhotoKit(query: query, startDate: startDate, endDate: endDate, limit: limit)
    }

    /// OCR-text matches, kept apart from content: "dog" here means the word
    /// appears in the photo (a sign, a label), not that a dog is pictured.
    private func searchText(query: String, start: Date?, end: Date?, limit: Int) -> (String, Bool) {
        switch PhotosIntegration.searchByText(query: query, start: start, end: end, limit: limit) {
        case .unavailable(let reason):
            return ("photo text search is unavailable: \(reason)", true)
        case .noMatch:
            return (jsonEncode(["count": 0, "matched_text": [], "search_method": "ocr_text", "photos": []] as [String: Any]), false)
        case .matched(let r):
            var results: [[String: Any]] = []
            r.assets.enumerateObjects { asset, _, _ in results.append(self.assetMetadata(asset, matched: "text")) }
            let response: [String: Any] = [
                "count": results.count,
                "matched_text": Array(r.matchedLabels.prefix(5)),
                "search_method": "ocr_text",
                "photos": results,
            ]
            return (withPeople(response), false)
        }
    }

    /// Count of photos whose scanned text matches, so a content search can point
    /// at them without mixing them in. Empty when there are none or no text index.
    private func textMatchHint(query: String, start: Date?, end: Date?) -> [String: Any] {
        guard case .matched(let r) = PhotosIntegration.searchByText(query: query, start: start, end: end, limit: 0),
              r.assets.count > 0 else { return [:] }
        return [
            "text_match_count": r.assets.count,
            "text_match_hint": "\(r.assets.count) photos contain the text '\(query)'. Use --match text to list them.",
        ]
    }

    private func searchViaPhotoKit(query: String?, startDate: String?, endDate: String?, limit: Int, extra: [String: Any] = [:]) -> (String, Bool) {
        var startDateObj: Date?
        var endDateObj: Date?
        if let startStr = startDate {
            guard let d = PhotosIntegration.parseDate(startStr) else {
                return ("invalid start format (use ISO 8601, e.g. 2026-01-15 or 2026-01-15T09:00:00Z)", true)
            }
            startDateObj = d
        }
        if let endStr = endDate {
            guard let d = PhotosIntegration.parseEndDate(endStr) else {
                return ("invalid end format", true)
            }
            endDateObj = d
        }

        // When filtering client-side by keyword, scan more assets than the limit
        // but cap the work so a no-match query can't walk the entire library.
        let hasQuery = !(query?.isEmpty ?? true)
        let scanCap = max(limit * 50, 500)
        let fetchLimit: Int? = hasQuery ? scanCap : limit
        let assets = PhotosIntegration.searchAllPhotos(start: startDateObj, end: endDateObj, fetchLimit: fetchLimit)

        var results: [[String: Any]] = []
        var examined = 0
        var hitScanCap = false
        let queryLower = query?.lowercased()

        assets.enumerateObjects { asset, _, stop in
            if results.count >= limit {
                stop.pointee = true
                return
            }
            if hasQuery && examined >= scanCap {
                hitScanCap = true
                stop.pointee = true
                return
            }
            examined += 1
            let metadata = self.assetMetadata(asset, matched: hasQuery ? "filename" : nil)
            if let q = queryLower {
                let filename = (metadata["filename"] as? String ?? "").lowercased()
                if !filename.contains(q) { return }
            }
            results.append(metadata)
        }

        var response: [String: Any] = [
            "count": results.count,
            "photos": results,
        ].merging(extra) { a, _ in a }
        if hasQuery {
            response["search_method"] = "filename"
            if hitScanCap {
                response["truncated"] = true
                response["scanned"] = examined
            }
        }
        return (withPeople(response), false)
    }

    private func searchInAlbum(albumName: String, query: String?, startDate: String?, endDate: String?, limit: Int) -> (String, Bool) {
        guard let album = PhotosIntegration.findAlbum(name: albumName) else {
            return ("no album found with name: \(albumName)", true)
        }

        var startDateObj: Date?
        var endDateObj: Date?
        if let startStr = startDate {
            guard let d = PhotosIntegration.parseDate(startStr) else {
                return ("invalid start format (use ISO 8601, e.g. 2026-01-15 or 2026-01-15T09:00:00Z)", true)
            }
            startDateObj = d
        }
        if let endStr = endDate {
            guard let d = PhotosIntegration.parseEndDate(endStr) else {
                return ("invalid end format", true)
            }
            endDateObj = d
        }

        let assets = PhotosIntegration.searchInAlbum(album, start: startDateObj, end: endDateObj)

        var results: [[String: Any]] = []
        var examined = 0
        var hitScanCap = false
        let hasQuery = !(query?.isEmpty ?? true)
        let scanCap = max(limit * 50, 500)
        let queryLower = query?.lowercased()

        assets.enumerateObjects { asset, _, stop in
            if results.count >= limit {
                stop.pointee = true
                return
            }
            if hasQuery && examined >= scanCap {
                hitScanCap = true
                stop.pointee = true
                return
            }
            examined += 1
            let metadata = self.assetMetadata(asset)
            if let q = queryLower {
                // Album keyword matching is filename-based (consistent with the
                // top-level filename fallback). A prior `description` check was
                // dead — assetMetadata never emits that field — so it only ever
                // matched filenames while implying more; removed for honesty.
                let filename = (metadata["filename"] as? String ?? "").lowercased()
                if !filename.contains(q) { return }
            }
            results.append(metadata)
        }

        var response: [String: Any] = [
            "count": results.count,
            "album": albumName,
            "photos": results,
        ]
        if hasQuery && hitScanCap {
            response["truncated"] = true
            response["scanned"] = examined
        }
        return (withPeople(response), false)
    }

    private func listAlbums() -> (String, Bool) {
        let albums = PhotosIntegration.listAlbums().map {
            ["name": $0.name, "type": $0.shared ? "shared" : "own", "count": $0.count] as [String: Any]
        }
        return (jsonEncode(["count": albums.count, "albums": albums] as [String: Any]), false)
    }

    // MARK: - People (face recognition)

    private func searchByPerson(name: String, startDate: String?, endDate: String?, limit: Int) -> (String, Bool) {
        var startDateObj: Date?
        var endDateObj: Date?
        if let startStr = startDate {
            guard let d = PhotosIntegration.parseDate(startStr) else {
                return ("invalid start format (use ISO 8601, e.g. 2026-01-15 or 2026-01-15T09:00:00Z)", true)
            }
            startDateObj = d
        }
        if let endStr = endDate {
            guard let d = PhotosIntegration.parseEndDate(endStr) else {
                return ("invalid end format", true)
            }
            endDateObj = d
        }

        guard let result = PhotosIntegration.searchByPerson(name: name, start: startDateObj, end: endDateObj, limit: limit) else {
            // Distinguish "no such person" from "person has no photos in range" by
            // checking whether the name matches anyone, and suggest near matches.
            if let people = PhotosIntegration.fetchNamedPeople() {
                let suggestions = peopleSuggestions(people, near: name)
                var msg = "no recognized person matching '\(name)'."
                if !suggestions.isEmpty {
                    msg += " Did you mean: \(suggestions.joined(separator: ", "))?"
                }
                msg += " Use `photos search --match people` to list recognized people."
                return (msg, true)
            }
            return ("recognized-people search is unavailable (could not read the Photos face-recognition database).", true)
        }

        var results: [[String: Any]] = []
        result.assets.enumerateObjects { asset, _, stop in
            if results.count >= limit {
                stop.pointee = true
                return
            }
            results.append(self.assetMetadata(asset, matched: "person"))
        }

        let response: [String: Any] = [
            "count": results.count,
            "search_method": "person",
            "matched_people": result.matchedPeople,
            "photos": results,
        ]
        return (withPeople(response), false)
    }

    private func listPeople() -> (String, Bool) {
        guard let people = PhotosIntegration.fetchNamedPeople() else {
            return ("recognized-people listing is unavailable (could not read the Photos face-recognition database).", true)
        }
        let names = people.map { $0.label }
        let response: [String: Any] = [
            "count": names.count,
            "people": names,
        ]
        return (jsonEncode(response), false)
    }

    /// Best-effort near matches for an unrecognized name (substring on either
    /// direction), capped for a readable error message.
    private func peopleSuggestions(_ people: [PhotosIntegration.NamedPerson], near name: String) -> [String] {
        let q = PhotosIntegration.normalizePersonName(name)
        guard !q.isEmpty else { return [] }
        let firstToken = q.split(separator: " ").first.map(String.init) ?? q
        let matches = people.filter { p in
            [p.fullName, p.displayName].compactMap { $0 }
                .map(PhotosIntegration.normalizePersonName)
                .contains { $0.contains(firstToken) || firstToken.contains($0) }
        }
        return Array(matches.map { $0.label }.prefix(5))
    }

    // MARK: - Fetch

    private func fetch(id: String, fullResolution: Bool) -> (String, Bool) {
        guard let asset = PhotosIntegration.findAsset(id: id) else {
            return ("no photo found with id: \(id)", true)
        }

        let export = fullResolution
            ? PhotosIntegration.requestFullResImage(asset)
            : PhotosIntegration.requestResizedImage(asset, maxDimension: 1568)

        guard let data = export.data else {
            return ("failed to export photo", true)
        }

        let result = host.fileSink.deliver(filename: export.filename, data: data)
        switch result {
        case .success(let ref):
            var response: [String: Any] = [
                ref.key: ref.value,
                "filename": export.filename,
            ]
            if !fullResolution {
                response["note"] = "Resized to max 1568px. Use full_resolution: true for the original."
            }
            return (jsonEncode(response), false)
        case .failure(let error):
            return ("upload failed: \(error)", true)
        }
    }

    // MARK: - Import

    /// Each file is its own change block, so one bad file doesn't sink the rest.
    private func importFiles(_ paths: [String]) -> (String, Bool) {
        var imported: [[String: Any]] = []
        var failed: [[String: Any]] = []
        for raw in paths {
            let path = (raw.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard Permissions.allowsReading(path), FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                failed.append(["path": raw, "error": "file not found"])
                continue
            }
            do {
                let id = try PhotosIntegration.importFile(URL(fileURLWithPath: path))
                imported.append(["path": raw, "id": id])
            } catch {
                failed.append(["path": raw, "error": error.localizedDescription])
            }
        }
        let response: [String: Any] = ["imported_count": imported.count, "imported": imported, "failed": failed]
        return (jsonEncode(response), imported.isEmpty)
    }

    // MARK: - LLM payload formatting

    private func assetMetadata(_ asset: PHAsset, matched: String? = nil) -> [String: Any] {
        var entry: [String: Any] = [
            "id": asset.localIdentifier,
            "width": asset.pixelWidth,
            "height": asset.pixelHeight,
            "media_subtype": mediaSubtypeLabels(asset.mediaSubtypes),
        ]
        if let matched = matched {
            entry["matched"] = matched
        }

        if let created = asset.creationDate {
            entry["created"] = DateFormatting.iso(created)
        }

        if let modified = asset.modificationDate {
            entry["modified"] = DateFormatting.iso(modified)
        }

        let resources = PHAssetResource.assetResources(for: asset)
        if let primary = resources.first {
            entry["filename"] = primary.originalFilename
        }

        if let location = asset.location {
            entry["location"] = [
                "latitude": location.coordinate.latitude,
                "longitude": location.coordinate.longitude,
            ]
        }

        if asset.isFavorite {
            entry["favorite"] = true
        }

        return entry
    }

    private func mediaSubtypeLabels(_ subtypes: PHAssetMediaSubtype) -> [String] {
        var labels: [String] = []
        if subtypes.contains(.photoPanorama) { labels.append("panorama") }
        if subtypes.contains(.photoHDR) { labels.append("hdr") }
        if subtypes.contains(.photoScreenshot) { labels.append("screenshot") }
        if subtypes.contains(.photoLive) { labels.append("live") }
        if subtypes.contains(.photoDepthEffect) { labels.append("depth") }
        return labels
    }

    /// Encode a search response, tagging each photo with the named people in it.
    /// One lookup per response rather than per asset. Unreadable face data just
    /// omits the field: names are an extra, not what the search answered.
    private func withPeople(_ response: [String: Any]) -> String {
        guard let photos = response["photos"] as? [[String: Any]] else { return jsonEncode(response) }
        let uuid = { (p: [String: Any]) in (p["id"] as? String)?.split(separator: "/").first.map(String.init) }
        guard let names = PhotosIntegration.namedPeople(inAssetUUIDs: photos.compactMap(uuid)) else {
            return jsonEncode(response)
        }
        var out = response
        out["photos"] = photos.map { p -> [String: Any] in
            guard let u = uuid(p), let n = names[u] else { return p }
            return p.merging(["people": n]) { a, _ in a }
        }
        return jsonEncode(out)
    }

    private func jsonEncode(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}
