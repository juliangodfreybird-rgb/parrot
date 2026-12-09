# Parrot map packs v1

Map packs are derived from OpenStreetMap data © OpenStreetMap contributors, available under the Open Database License (ODbL). Keep the attribution and license with published packs. The source data is available at https://www.openstreetmap.org/copyright.

## Build and publish

Use Python 3.9+ and Homebrew's `osmium-tool`. Use the same output directory for each region, and retain its local `.regions` directory. Rebuilding a region replaces its previous contribution. Tiles shared by regions are merged by OSM ID, preferring the extract with the newer timestamp. Publish from a single build directory so that each manifest includes all intended regions.

```sh
brew install osmium-tool
curl -fL https://download.geofabrik.de/north-america/us/new-jersey-latest.osm.pbf -o new-jersey.osm.pbf
python3 tools/mappacks/build.py --pbf new-jersey.osm.pbf --out map-packs --region new-jersey
```

Set up the macOS Keychain once using the R2 S3 API credentials. Each command prompts for the corresponding value. For `endpoint`, enter `https://<account-id>.r2.cloudflarestorage.com/<bucket-name>` (use the account's R2 S3 endpoint and append the bucket name).

```sh
security add-generic-password -U -s parrot-r2 -a access_key_id -w
security add-generic-password -U -s parrot-r2 -a secret_access_key -w
security add-generic-password -U -s parrot-r2 -a endpoint -w
python3 tools/mappacks/upload.py --dir map-packs
```

The S3 endpoint is used for publishing. Set the iPhone's **Map pack server** to the bucket's public base URL. An empty field disables pack requests. The default is the Parrot R2 public URL. Run the Python tests with `cd tools/mappacks && python3 -m unittest`.

## Manifest and tile names

`manifest.json` at the root has this shape (the checksum is abbreviated here).

```json
{
  "version": 1,
  "generatedAt": "2026-12-09T20:00:00Z",
  "osmTimestamp": "2026-12-09T00:00:00Z",
  "regions": ["new-jersey"],
  "tiles": {
    "n40.3_w74.7": {
      "bytes": 123456,
      "sha256": "a64b…",
      "bbox": [40.3, -74.7, 40.4, -74.6]
    }
  }
}
```

The bounding box order is south, west, north, east. Tile IDs encode the southwest corner of a fixed 0.1° grid, using `n/s` for latitude and `e/w` for longitude. The builder emits tiles with retained features. Extract boundaries can leave partial tiles. Missing coverage falls through to the live providers. `osmTimestamp` is the oldest contributing replication timestamp, or null if an extract has no timestamp.

Each tile is stored at `tiles/<id>/<sha256>.json.gz`. `bytes` and the lowercase SHA-256 refer to the entire compressed file. Serve tiles as `application/gzip` with `Cache-Control: public, max-age=86400` and no Content-Encoding. Serve the manifest as `application/json` with `Cache-Control: public, max-age=300`. Upload tiles before the manifest. Keep earlier tile objects available while clients may still be using earlier manifests, which are cached in memory for up to a day.

## Tile payload

The gzip payload is UTF-8 JSON with `version: 1` and a `town` object in `OverpassStreets.RawTown` shape.

```json
{
  "version": 1,
  "town": {
    "points": [
      101, {"latitude": 40.35, "longitude": -74.701},
      102, {"latitude": 40.35, "longitude": -74.699}
    ],
    "ways": [{"id": 5, "nodes": [101, 102], "tags": {"highway": "residential", "name": "Elm Street"}}],
    "places": [{
      "coordinate": {"latitude": 40.35, "longitude": -74.699},
      "kind": "bakery",
      "name": "Elm Bakery",
      "openingHours": "24/7"
    }],
    "buildings": []
  }
}
```

Coordinates are decimal degrees. Node, way, and building IDs are signed 64-bit OSM IDs. The `points` array alternates between node IDs and coordinates, matching Swift Codable’s representation for `[Int64: Coordinate]`. A street keeps its entire ordered node list and all corresponding points in each grid cell crossed by any segment, including cells touched along a boundary. Shared OSM node IDs preserve connectivity across tiles.

Places use `TownPlace.Kind` raw values. `name`, `openingHours`, `entrance` (coordinate), `buildingID` and `bounds` (`minlat`, `minlon`, `maxlat`, `maxlon` for park/garden areas) are optional. Venue nodes and ways can use accessible entrance nodes. Multipolygon relations supply POI geometry. Buildings use `{"id": …, "outline": [coordinates…]}`. The outline excludes the repeated closing point. Building ways support Town Wander's obstruction checks near entrances.

The client verifies and merges the required tiles, attaches the manifest's OSM timestamp, and stores the resulting town through TownCache. Both compressed and decompressed tile payloads are limited to 50 MiB.
