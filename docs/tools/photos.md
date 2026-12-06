# photos — Photos

Search the Apple Photos library by ML-recognized content, recognized people,
album, date, or filename, export a single photo to a local file, and import
image or video files into the library. Import is the only action that changes
the library; it only ever adds.

**Access:** read/write (`import` is the only write)
**Permissions:** Photos (the first access triggers the system dialog; grant in
System Settings → Privacy & Security → Photos). `fetch` also writes the exported
image into the tool's output directory.
**Verified on:** macOS 27.0 (26A428) — see [COMPATIBILITY.md](./COMPATIBILITY.md).

## Actions

- **albums** — list your own and shared albums with their `name`, `type`
  (`own` or `shared`) and item `count`. Automatic albums such as Screenshots are
  left out, though `search --album` still accepts them.
- **search** — find photos and return their metadata (id, dimensions, filename,
  created/modified dates, location, favorite flag, and `people`: the named
  people Photos recognized in it; unnamed faces are left out). Matching is layered:
  - `--query` runs an ML-label ("content") search first — the words Photos has
    recognized in the image (car, dog, beach). Each result is tagged
    `matched: content`.
  - `--person NAME` (or `--match people --query NAME`) restricts to photos *of* a
    recognized person via face recognition; results tagged `matched: person`.
  - `--match people` with no name **lists** the recognized people in the library.
  - `--album NAME` filters to an album (exact title); `--query` inside an album
    matches filenames only.
  - `--match text` searches the words Photos read *inside* the image (signs,
    receipts, labels; macOS 27+), tagged `matched: text`. Other `--query`
    searches never mix these in; they report `text_match_count` instead.
  - `--match content|filename|people|text` constrains which matcher runs; with
    no ML hit and no constraint, `--query` falls back to a filename match
    (`matched: filename`).
  - `--start` / `--end` (ISO 8601) bound by capture date; `--limit`
    caps results (default 20).
- **fetch** — export one photo by `--id` (a local identifier from a search
  result) into the output dir and return its path. Default is a JPEG resized to
  max 1568px (for LLM vision); pass `--full_resolution` for the original.
- **import** — copy one or more image/video files (`--path`, repeatable) into
  the library and return each new item's `id`. Each file succeeds or fails on
  its own; the call errors only if nothing was imported.

Run `apple-tools photos --help` for the exact parameters of each action.

## Examples

```bash
apple-tools photos albums
apple-tools photos search --query "beach" --start 2026-06-01 --limit 10
apple-tools photos search --person "Sandy Ford"
apple-tools photos search --match people
apple-tools photos search --query receipt --match text
apple-tools photos fetch --id "A1B2C3D4-.../L0/001" --full_resolution
apple-tools photos import --path ~/Downloads/receipt.jpg --path ~/Desktop/clip.mov
```

## Shortcomings

- **Import is the only write.** The tool cannot delete, edit, favorite, tag,
  or organize photos, and cannot create, rename, or add to albums — imports
  land in the library only, not in any album.
- **An import can't be undone by the tool.** There is no `delete`, and a wrong
  import stays until you remove it in Photos. macOS asks the person at the
  screen to confirm every delete an app requests, and a photo the tool itself
  just imported gets no exemption. Tried on macOS 27.2.1 (#97): the delete
  request for a freshly imported test image sat unanswered for 30 seconds, the
  photo stayed in the library, and the confirmation dialog stayed on screen
  after the tool had exited. An unattended run would stall and leave a dialog
  behind, so the action isn't offered. For the same reason `import` has no
  test against the real library.
- **Re-importing makes a duplicate.** Photos doesn't dedupe files added this
  way, so importing the same file twice gives two copies.
- **Import picks photo vs. video by file extension.** Anything that isn't an
  image or movie type (PDFs, audio) is refused per file. Imported videos get an
  id but, like all videos, don't show up in `search` and can't be `fetch`ed.
- **An album's `count` includes videos**, so it can exceed what `search` returns.
- **Images only; videos are invisible.** Every fetch predicate is
  `mediaType == image` (`searchAllPhotos`, `searchInAlbum`, PSI, and person
  search all pin it), so videos never appear in results and can't be fetched.
  Live Photos surface as their still image (tagged `media_subtype: live`).
- **`fetch` downscales by default.** Without `--full_resolution` the export is
  resized to a max of 1568px and re-encoded as JPEG (`requestResizedImage`,
  quality 0.85); the returned file is not the original. Full-res HEIC/HEIF
  originals are also transcoded to JPEG (quality 0.95) so downstream consumers
  don't need HEIF support (`requestFullResImage`).
- **Album lookup is exact-match only.** `findAlbum` matches on
  `localizedTitle == name`, so an album name must be typed exactly — no fuzzy or
  partial matching — and keyword search *within* an album is filename-based, not
  content-based (the old content check was dead code and was removed).
- **ML-content and people search read Photos' internal SQLite databases
  directly** (`Photos.sqlite` for faces; for labels, `psi.sqlite` on macOS 26
  and earlier or `leo.sqlite` from macOS 27 — whichever is present, detected by
  probing rather than by OS version). If neither index is there or its schema is
  unrecognized, content search returns an explicit "content search is
  unavailable" error and people search returns an "unavailable" error. Neither
  degrades quietly: an empty result is reserved for a search that genuinely
  matched nothing, because a caller cannot otherwise tell "no photos of dogs"
  from "we could not look".
- **Text search is macOS 27+ and one word at a time.** macOS 26's index has no
  scanned text, so `--match text` reports unavailable there. Each scanned word
  is matched separately, so a multi-word query like `trader joe` finds nothing.
- **Filename fallback scan is capped.** A keyword with no ML hit scans at most
  `max(limit*50, 500)` assets newest-first; a matching filename older than that
  cutoff won't be found (the response flags `truncated: true` when the cap is
  hit).
- **Date filtering deliberately ignores the search index's own timestamp.** ML
  results are re-fetched through PhotoKit for correct `creationDate` ordering
  and range filtering, because the index's date column is an *indexing* time,
  not capture time, in both the old and new formats (see the #32 regression note
  in code).
- **iCloud originals are downloaded on `fetch`.** Export sets
  `isNetworkAccessAllowed = true`, so fetching a photo whose original lives only
  in iCloud will pull it over the network (and can be slow or fail offline).

## Testing gaps

What `make test` can't prove for this tool (see [Tests/README.md](../../Tests/README.md)).

- **Keyword search can't be planted.** Photos labels an image some time after import, so the read-only group tries a list of common subjects and remembers which ones hit.
- **Import has no live test and won't get one.** A photo the tool imports can only be removed by clicking a system dialog (#97), so every run would leave one in the library.
