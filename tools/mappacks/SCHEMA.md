# Parrot map packs

Map packs are derived from OpenStreetMap data © OpenStreetMap contributors, available under the Open Database License (ODbL). Keep the attribution and license with published packs. The source data is available at https://www.openstreetmap.org/copyright.

## Build and publish

Use Python 3.9+ and Homebrew's `osmium-tool`. Use a fresh output directory for v2 and keep its hidden build state and upload ledger. From the repository root:

```sh
python3 tools/mappacks/build.py --pbf-dir "$HOME/Developer/parrot-mapdata/us/pbf" --out "$HOME/Developer/parrot-mapdata/us/map-packs-v2"
python3 tools/mappacks/upload.py --dir "$HOME/Developer/parrot-mapdata/us/map-packs-v2"
```

The directory scan selects completed `*.osm.pbf` files. To build a single extract, use `--pbf <file>` and optionally `--region <id>`. The builder uses CPU count minus two workers by default, with a minimum of one. Use `--jobs N` to tune simultaneous extraction and tile compression for available RAM and disk bandwidth. State extraction streams OPL from osmium into a bounded-cache on-disk node index and disk-backed tile spools. Per-region tile snapshots allow resumable builds. Changed inputs are re-extracted automatically. `--force` re-extracts selected sources. A rebuilt region replaces its prior contribution, including deleted entries. Overlaps are merged by OSM feature ID, preferring the newer extraction timestamp and then the lexicographically later region ID for ties.

Set up the macOS Keychain once using the R2 S3 API credentials. Each command prompts for the corresponding value. For `endpoint`, enter `https://<account-id>.r2.cloudflarestorage.com/<bucket-name>`.

```sh
security add-generic-password -U -s parrot-r2 -a access_key_id -w
security add-generic-password -U -s parrot-r2 -a secret_access_key -w
security add-generic-password -U -s parrot-r2 -a endpoint -w
```

Set the iPhone's **Map pack server** to the bucket's public base URL if using a different bucket from the app default. An empty field disables pack requests. Deploy v2 to a separate bucket if older app releases must keep using the v1 root. The uploader uses eight workers and a destination-scoped SQLite ledger, with retries for connection errors, throttling and transient server errors. It publishes tiles, then cell manifests, then the root. Preserve the ledger across retries. If objects are removed or replaced outside the uploader, remove the local ledger before republishing. Both commands report the number of objects referenced by the new root. The uploader leaves older objects in place so cached manifests can still resolve.

Run Python tests with `cd tools/mappacks && python3 -m unittest`.

## V2 index

```json
{
  "version": 2,
  "generatedAt": "2026-12-09T20:00:00Z",
  "osmTimestamp": "2026-12-09T00:00:00Z",
  "regions": ["new-jersey"],
  "cells": {"n40_w75": {"sha256": "a64b…", "bytes": 1234}}
}
```

`manifest.json` references a content-addressed JSON object at `cells/<cell>/<sha256>.json` for each occupied one-degree cell. Each cell contains `{"tiles": {"n40.3_w74.7": {"sha256": "…", "bytes": 123456}}}`, with up to 100 tile entries. Tile IDs encode the southwest corner of a 0.1° grid; cell IDs use the floored whole-degree corner. Both use `n/s` for latitude and `e/w` for longitude. For example, `n40.3_w74.7` belongs to `n40_w75`. Cells are fetched on demand and verified by size and SHA-256. The client caches the root in memory for a day. `osmTimestamp` is the oldest contributing replication timestamp, or null if an extract lacks one. Extract boundaries may leave partial tiles. Missing coverage falls through to the live providers.

Tiles live at `tiles/<id>/<sha256>.json.xz`. The SHA-256 and size are for the entire XZ file. Files use Python stdlib XZ, LZMA2 preset 3 with CRC32, decoded by Apple's `COMPRESSION_LZMA`. The uploader serves them as `application/x-xz` without Content-Encoding, so the client can verify compressed bytes before decompressing. The limits are 50 MiB for compressed and decompressed tiles, 64 KiB per cell index and 16 MiB for the root. The root uses `Cache-Control: public, max-age=300`; content-addressed objects use `max-age=86400`.

## V2 tile

```json
{
  "version": 2,
  "points": [50000, 1000, 0, 1000],
  "border": [[0, 102]],
  "strings": ["", "Elm Street"],
  "ways": [[[9, 1, 0, 0, 0, 0, 0], [0, 1]]],
  "places": [{"coordinate": {"latitude": 40.35, "longitude": -74.699}, "kind": "bakery"}],
  "buildings": []
}
```

- `points` is a flat array of latitude and longitude delta pairs in millionths of a degree. The first pair is relative to the tile's southwest corner. Later pairs are relative to the previous point. Longitude deltas wrap to ±180°.
- `border` maps zero-based point indices to positive, stable OSM node IDs. Road segments that touch multiple tiles are copied into each tile with both endpoints keyed. This preserves shared topology even when unrelated nodes have identical coordinates. Other points, including interior junctions, share indices within their tile.
- `ways` contains pairs of tag codes and arrays of local point indices. Each row covers one contiguous run of a way in the tile. Douglas–Peucker uses a 0.75 m tolerance and pins endpoints, shared or repeated vertices, and both endpoints of each copied segment. It retains additional samples to avoid introducing simplified spans longer than 35 m between original samples.
- `places` retains the v1 POI shape, using `TownPlace.Kind` raw values and optional `name`, `openingHours`, `entrance`, `bounds` and `buildingID`. `buildingID`, when present, indexes the tile's building array.
- `buildings` contains open outline rings in the same delta format as `points`, restarting from the tile origin for each ring. For indoor venues, retain the owned building and possible blockers whose bounds intersect the entry search area. The search reaches 25 m around the POI and 80 m around a mapped entrance. The builder includes nearby venues across tile and state boundaries. Rings are simplified with a 0.5 m tolerance while keeping mapped entrance vertices. The rings carry no OSM IDs.

The seven tag codes are highway, name index, service, access, foot, bicycle and flags, in that order. Name code 0 is absent. Other enum values below are indexed from zero. Unknown service and access values use `other`. Flags are bit 0 for `tunnel=yes` and bit 1 for `footway=sidewalk`.

| Code table | Values in index order |
| --- | --- |
| Highway | absent, bridleway, cycleway, footway, living_street, path, pedestrian, primary, primary_link, residential, secondary, secondary_link, service, steps, tertiary, tertiary_link, track, unclassified |
| Service | absent, other, driveway, parking_aisle, drive-through, emergency_access, alley, parking, drive_through |
| Access / foot / bicycle | absent, yes, designated, permissive, official, no, private, other |

## V1 compatibility

The client also accepts a v1 root with inline `tiles` entries containing `sha256`, `bytes` and optional bounds metadata. V1 objects use `tiles/<id>/<sha256>.json.gz`, with the same size and checksum rules. The gzip payload is UTF-8 JSON with `version: 1` and a `town` in `OverpassStreets.RawTown` shape. Its `points` array alternates OSM node IDs and coordinate objects, ways list OSM node IDs and string tags, and buildings carry OSM IDs and coordinate outlines. The client expands v2 into the same RawTown representation and attaches the root's OSM timestamp before saving through TownCache.
