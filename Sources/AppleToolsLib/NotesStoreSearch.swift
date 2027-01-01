import Foundation
import SQLite3

/// `notes search`, served by reading the on-disk Notes store directly.
///
/// The original AppleScript search times out on large stores (issue #13).
/// `plaintext contains` was the obvious culprit, but the `whose name contains`
/// half is just as fatal on a broad query: AppleScript's `whose` filter costs
/// one Apple-event round-trip per match, so a query matching ~2k notes blows
/// the 60s deadline even title-only (measured: "meeting"/129 matches → 3.3s;
/// "a"/~2000 matches → timeout). The backend, not the clause, is the problem.
///
/// So both modes read `NoteStore.sqlite` read-only instead:
///  - **title (default):** a `ZTITLE1 LIKE` scan — ~10ms, no decompression.
///  - **`fullText`:** title OR gunzipped body substring scan — ~200ms for a
///    full-store sweep (see bench/notes_fulltext_bench.swift), vs. the 60s the
///    AppleScript path blows.
///
/// Caveats (same shape as NotesChecklistStore, which reads the same store):
///  - **Not real-time.** Notes flushes to this store on its own cadence; a
///    note created/renamed seconds ago may not match yet. Callers that need a
///    just-written note should `read` it by id/title (real-time), not search.
///  - **Read-only.** Never writes the store.
///  - **Fails loudly.** A store that can't be opened, or whose schema Apple has
///    moved, throws — it is never reported as "nothing matched", which for a
///    search tool is the most convincing possible way to be wrong (ADR-0004).
///    Encrypted notes (whose body won't gunzip) are still skipped under
///    `fullText` rather than failing: that's a per-note limit, not a store one.
public enum NotesStoreSearch {

    /// One search hit. Mirrors NotesIntegration.NoteSummary's fields so the
    /// caller can map it straight onto the existing search output schema.
    public struct Hit {
        public let id: String
        public let title: String
        public let modified: String   // ISO 8601
        public let snippet: String
    }

    /// Title substring search (default) or title+body (`fullText`), newest
    /// first, case-insensitive. Throws if the store can't be read.
    public static func search(query: String, folder: String?, fullText: Bool) throws -> [Hit] {
        guard !query.isEmpty else { return [] }

        // AND-of-terms: a multi-word query matches when every word appears
        // somewhere (title for the default path; title OR body under fullText),
        // in any order — not only as an adjacent phrase (issue #45). Strip only
        // generic stopwords; if that empties the query (a bare "the"), fall back
        // to matching the raw words so single-word behavior is unchanged.
        var terms = QueryTerms.tokenize(query)
        if terms.isEmpty { terms = QueryTerms.tokenize(query, stopwords: []) }
        guard !terms.isEmpty else { return [] }

        return try scan(terms: terms, folder: folder, fullText: fullText)
    }

    /// Every note in `folder` (or the whole store), newest first. `search`
    /// cannot answer this — it needs a term to match on — so enumeration, and
    /// the change detection built on it, needs its own entry point.
    public static func list(folder: String?) throws -> [Hit] {
        return try scan(terms: [], folder: folder, fullText: false)
    }

    /// Columns this reader cannot work without. `ZDATA` only matters under
    /// `fullText`; requiring it for a title scan would strand title search on a
    /// change that never touched it.
    static func expectations(fullText: Bool) -> [(table: String, columns: Set<String>)] {
        return [
            ("ZICCLOUDSYNCINGOBJECT",
             ["Z_PK", "ZTITLE1", "ZTITLE2", "ZMODIFICATIONDATE1", "ZMARKEDFORDELETION", "ZNOTEDATA", "ZFOLDER"]),
            ("ZICNOTEDATA", fullText ? ["Z_PK", "ZDATA"] : ["Z_PK"]),
        ]
    }

    /// Shared store read. No terms means no title filter, i.e. match everything.
    private static func scan(terms: [String], folder: String?, fullText: Bool) throws -> [Hit] {
        let storePath = NotesChecklistStore.storePath
        guard Permissions.allowsReading(storePath), FileManager.default.isReadableFile(atPath: storePath) else {
            throw NotesIntegration.NotesError.storeUnreadable(
                "the Notes store is not readable at \(storePath) — grant Full Disk Access in System Settings → Privacy & Security")
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(storePath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = db else {
            sqlite3_close(db)
            throw NotesIntegration.NotesError.storeUnreadable("the Notes store could not be opened for reading")
        }
        defer { sqlite3_close(db) }

        guard SQLiteSchema.validate(db, expectations: expectations(fullText: fullText)) else {
            throw NotesIntegration.NotesError.storeUnreadable("the Notes store is in an unrecognized format")
        }

        let storeUUID = persistentStoreUUID(db)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)  // SQLITE_TRANSIENT

        // ZMARKEDFORDELETION filters out Recently Deleted notes. Under fullText
        // we need the body blob; title-only avoids the gunzip entirely and lets
        // SQLite do the matching with a LIKE.
        var sql = """
        SELECT o.Z_PK, o.ZTITLE1, o.ZMODIFICATIONDATE1\(fullText ? ", d.ZDATA" : "")
        FROM ZICCLOUDSYNCINGOBJECT o
        JOIN ZICNOTEDATA d ON o.ZNOTEDATA = d.Z_PK
        LEFT JOIN ZICCLOUDSYNCINGOBJECT f ON o.ZFOLDER = f.Z_PK
        WHERE (o.ZMARKEDFORDELETION = 0 OR o.ZMARKEDFORDELETION IS NULL)
        """
        // Title path: one LIKE per term, AND'd, so all words must be in the
        // title (in any order). fullText defers matching to the body scan below.
        if !fullText {
            for _ in terms { sql += " AND o.ZTITLE1 LIKE ? ESCAPE '\\'" }
        }
        if folder != nil { sql += " AND f.ZTITLE2 = ?" }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw NotesIntegration.NotesError.storeUnreadable(
                "the Notes store could not be queried: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }

        var bindIdx: Int32 = 1
        if !fullText {
            for term in terms {
                sqlite3_bind_text(stmt, bindIdx, "%\(SQLEscaping.escapeLIKE(term))%", -1, transient)
                bindIdx += 1
            }
        }
        if let folder = folder {
            sqlite3_bind_text(stmt, bindIdx, folder, -1, transient)
        }

        var hits: [(modified: Double, hit: Hit)] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let pk = sqlite3_column_int64(stmt, 0)
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let zmod = sqlite3_column_double(stmt, 2)

            var snippet = ""
            if fullText {
                guard let blobPtr = sqlite3_column_blob(stmt, 3) else { continue }
                let blob = Data(bytes: blobPtr, count: Int(sqlite3_column_bytes(stmt, 3)))
                guard let inflated = NotesChecklistStore.gunzip(blob),
                      let body = NotesChecklistStore.plaintext(fromInflated: inflated) else { continue }
                guard QueryTerms.allTermsMatch(terms, inAnyOf: [title, body]) else { continue }
                snippet = self.snippet(from: body, terms: terms)
            }
            // (title-only matching is done by the SQL LIKE; that path has no body snippet)

            let id = storeUUID.map { "x-coredata://\($0)/ICNote/p\(pk)" } ?? "p\(pk)"
            let modified = DateFormatting.iso(Date(timeIntervalSinceReferenceDate: zmod))
            hits.append((zmod, Hit(id: id, title: title, modified: modified, snippet: snippet)))
        }

        // Newest first — deterministic and the most useful default ordering.
        return hits.sorted { $0.modified > $1.modified }.map { $0.hit }
    }

    // MARK: - Helpers

    /// The persistent store UUID used in AppleScript note ids
    /// (`x-coredata://<uuid>/ICNote/p<pk>`), read from Z_METADATA.
    private static func persistentStoreUUID(_ db: OpaquePointer?) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT Z_UUID FROM Z_METADATA LIMIT 1", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: c)
    }

    /// Build a snippet centered on the first matching term, so a multi-word hit
    /// shows *why* it matched instead of always the note's opening line (#45).
    /// If no term is found in the body — the match came from the title alone —
    /// fall back to the head-of-body snippet.
    private static func snippet(from body: String, terms: [String]) -> String {
        let lower = body.lowercased()
        let firstHit = terms
            .compactMap { lower.range(of: $0)?.lowerBound }
            .min()
        guard let hit = firstHit else { return snippet(from: body) }

        // Window ~40 chars before the match through ~200 total, on a word
        // boundary where cheap. A leading ellipsis signals a mid-note excerpt.
        let lead = 40, width = 200
        let start = body.index(hit, offsetBy: -lead, limitedBy: body.startIndex) ?? body.startIndex
        let end = body.index(start, offsetBy: width, limitedBy: body.endIndex) ?? body.endIndex
        var excerpt = String(body[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        if start > body.startIndex { excerpt = "…" + excerpt }
        return excerpt
    }

    /// Head-of-body snippet (old AppleScript behavior): drop the first line (the
    /// title), trim leading whitespace/newlines, cap at 200. Used when the match
    /// was title-only.
    private static func snippet(from body: String) -> String {
        guard let firstLF = body.firstIndex(of: "\n") else { return "" }
        let afterTitle = body[body.index(after: firstLF)...]
        let trimmed = afterTitle.drop { $0 == "\n" || $0 == " " }
        return String(trimmed.prefix(200))
    }
}
