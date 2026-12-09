#!/usr/bin/env python3
"""Build static Parrot map packs from an OSM extract."""
import argparse
from collections import OrderedDict, defaultdict
from concurrent.futures import ProcessPoolExecutor, as_completed
from datetime import datetime, timezone
import fcntl
from fractions import Fraction
from functools import lru_cache
import gzip
import hashlib
import json
import lzma
import os
from math import cos, radians
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import tempfile

from format_v2 import cell_id, encode, target_boxes

# Keep these in sync with OverpassStreets.query, RawTown.roadKind and placeKind.
COMMON_HIGHWAYS = frozenset("""
primary primary_link secondary secondary_link tertiary tertiary_link
unclassified residential living_street service track path cycleway
""".split())
MODE_HIGHWAYS = {
    "foot": frozenset(("pedestrian", "footway", "steps")),
    "bicycle": frozenset(("pedestrian", "footway", "bridleway")),
}
HIGHWAYS = COMMON_HIGHWAYS.union(*MODE_HIGHWAYS.values())
EXCLUDED_SERVICES = {"driveway", "parking_aisle", "drive-through", "emergency_access", "alley"}
ALLOWED_ACCESS = {"yes", "designated", "permissive", "official"}
WAY_TAGS = {"highway", "name", "area", "motorroad", "foot", "bicycle", "access", "service", "tunnel", "footway"}
AMENITIES = {
    "cafe": "café", "restaurant": "restaurant", "fast_food": "restaurant", "ice_cream": "ice cream shop",
    "library": "library", "pharmacy": "pharmacy", "bench": "bench",
}
SHOPS = frozenset("""
clothes shoes books gift bakery deli confectionery chocolate coffee tea wine cheese convenience
supermarket greengrocer florist jewelry boutique department_store variety_store toys games music art
craft stationery antiques second_hand charity outdoor sports bicycle kitchen houseware interior_decoration
cosmetics perfumery chemist newsagent photo electronics mall general ice_cream pastry beverages farm
fashion_accessories bag hobby video_games anime model musical_instrument
""".split())
SHOP_KINDS = {"bakery": "bakery", "ice_cream": "ice cream shop", "chemist": "pharmacy"}
GRID = 1_000_000  # A tenth of a degree in OSM's 1e-7 degree units.
TURN = 3600 * GRID
MAX_TILE_BYTES = 50 * 1024 * 1024
ESCAPE = re.compile(r"%([0-9a-fA-F]+)%")
POI_FILTERS = (
    "amenity=" + ",".join(sorted(AMENITIES)), "shop=" + ",".join(sorted(SHOPS)),
    "leisure=park,garden", "tourism=museum",
)


def street_allowed(tags):
    highway = tags.get("highway")
    access = tags.get("access")
    if (highway not in HIGHWAYS or tags.get("area") == "yes" or tags.get("motorroad") == "yes"
            or access in ("private", "no") or tags.get("service") in EXCLUDED_SERVICES):
        return False
    for mode, highways in MODE_HIGHWAYS.items():
        if highway not in COMMON_HIGHWAYS and highway not in highways:
            continue
        if mode in tags:
            if tags[mode] in ALLOWED_ACCESS:
                return True
        elif (access is None or access in ALLOWED_ACCESS) and (
            mode != "bicycle" or highway not in ("footway", "bridleway", "pedestrian")
        ):
            return True
    return False


def place_kind(tags):
    shop = tags.get("shop")
    if tags.get("access") in ("private", "no") or (shop is not None and shop not in SHOPS):
        return None
    if "amenity" in tags:
        return AMENITIES.get(tags["amenity"])
    if tags.get("leisure") in ("park", "garden"):
        return "park"
    if tags.get("tourism") == "museum":
        return "museum"
    return SHOP_KINDS.get(shop, "shop") if shop is not None else None


def tile_index(lat, lon):
    return min(lat // GRID, 899), (lon // GRID + 1800) % 3600 - 1800


def tile_id(tile):
    def label(index, positive, negative):
        whole, decimal = divmod(abs(index), 10)
        return f"{negative if index < 0 else positive}{whole}.{decimal}"
    lat, lon = tile
    return f"{label(lat, 'n', 's')}_{label(lon, 'e', 'w')}"


def segment_tiles(a, b):
    """Sample grid crossings and the open intervals between them exactly."""
    lat, lon = a
    end_lat, end_lon = b
    end_lon = lon + ((end_lon - lon + TURN // 2) % TURN - TURN // 2)
    delta_lat, delta_lon = end_lat - lat, end_lon - lon
    if lat // GRID == end_lat // GRID and lon // GRID == end_lon // GRID:
        if lat % GRID and lon % GRID and end_lat % GRID and end_lon % GRID:
            return {tile_index(lat, lon)}

    crossings = {Fraction(0), Fraction(1)}
    for start, end in ((lat, end_lat), (lon, end_lon)):
        low, high = sorted((start, end))
        for line in range((low // GRID + 1) * GRID, high, GRID):
            crossings.add(Fraction(line - start, end - start))

    def cells(value):
        index = value // GRID
        return (index - 1, index) if value % GRID == 0 else (index,)

    cuts = sorted(crossings)
    samples = cuts + [(start + end) / 2 for start, end in zip(cuts, cuts[1:])]
    return {
        (row, (col + 1800) % 3600 - 1800)
        for fraction in samples
        for row in cells(lat + delta_lat * fraction) if -900 <= row < 900
        for col in cells(lon + delta_lon * fraction)
    }


def coordinate(point):
    lat, lon = point
    return {"latitude": lat / 1e7, "longitude": lon / 1e7}


def envelope(points):
    south = min(point[0] for point in points)
    north = max(point[0] for point in points)
    west = min(point[1] for point in points)
    east = max(point[1] for point in points)
    if east - west > TURN // 2:
        west = min((p[1] for p in points if p[1] >= 0), default=west)
        east = max((p[1] for p in points if p[1] < 0), default=east) + TURN
    return south, west, north, east


def footprint_tiles(box):
    south, west, north, east = box
    return {
        tile_index(row * GRID, col * GRID)
        for row in range(max(-900, (south - 1) // GRID), min(899, north // GRID) + 1)
        for col in range((west - 1) // GRID, east // GRID + 1)
    }


def make_place(tags, kind, point, box=None, entrances=(), building=None):
    name = tags.get("name", "").strip()
    if any(fragment in name.lower() for fragment in ("funeral", "mortuary", "bail", "storage")):
        return None
    place = {"coordinate": coordinate(point), "kind": kind}
    if name:
        place["name"] = name
    if "opening_hours" in tags:
        place["openingHours"] = tags["opening_hours"]
    if box is not None and kind == "park":
        south, west, north, east = box
        place["bounds"] = {"minlat": south / 1e7, "minlon": west / 1e7,
                           "maxlat": north / 1e7, "maxlon": wrap(east) / 1e7}
    if kind not in ("bench", "park") and entrances:
        lat, lon = point
        # The local distance is sufficient for ranking entrances on one venue.
        scale = cos(radians(lat / 1e7))
        closest = min(entrances, key=lambda p: (p[0] - lat)**2 + (wrap(p[1] - lon) * scale)**2)
        place["entrance"] = coordinate(closest)
    if building is not None:
        place["buildingID"] = building
    return place


def wrap(lon):
    return (lon + TURN // 2) % TURN - TURN // 2


def unescape(text):
    return ESCAPE.sub(lambda match: chr(int(match[1], 16)), text)


def opl_record(line):
    fields = line.rstrip("\n").split(" ")
    obj = fields[0]
    values = {field[0]: field[1:] for field in fields[1:] if field}
    tags = {}
    for tag in values.get("T", "").split(","):
        if tag:
            key, value = tag.split("=", 1)
            tags[unescape(key)] = unescape(value)
    return obj[0], int(obj[1:]), values, tags


class NodeIndex:
    """Disk-backed lookup with bounded page and hot-node caches per state."""
    def __init__(self, path=":memory:"):
        self.db = sqlite3.connect(path)
        self.db.execute("PRAGMA journal_mode=OFF")
        self.db.execute("PRAGMA synchronous=OFF")
        self.db.execute("PRAGMA cache_size=-16384")
        self.db.execute("CREATE TABLE nodes (id INTEGER PRIMARY KEY, lat INTEGER, lon INTEGER, entrance INTEGER)")
        self.lookup = lru_cache(maxsize=32768)(self.find)

    def add(self, node_id, point, tags):
        entrance = ("entrance" in tags and tags["entrance"] not in ("no", "exit")
                    and tags.get("access") not in ("no", "private"))
        self.db.execute("INSERT INTO nodes VALUES (?, ?, ?, ?)", (node_id, *point, entrance))
        return entrance

    def find(self, node_id):
        return self.db.execute("SELECT lat, lon, entrance FROM nodes WHERE id = ?", (node_id,)).fetchone()

    def close(self):
        self.lookup.cache_clear()
        self.db.close()


class TileSpool:
    """Stage per-feature records on disk so only one tile is assembled at a time."""
    def __init__(self, directory):
        self.directory = directory
        self.files = OrderedDict()
        self.names = set()

    def write(self, tiles, kind, key, value, **extra):
        line = json.dumps([kind, key, value, extra], ensure_ascii=False, separators=(",", ":")) + "\n"
        for lat, lon in tiles:
            name = tile_id((lat, lon))
            self.names.add(name)
            handle = self.files.pop(name, None)
            if handle is None:
                if len(self.files) == 64:
                    self.files.popitem(last=False)[1].close()
                handle = (self.directory / name).open("a", encoding="utf-8")
            handle.write(line)
            self.files[name] = handle

    def close(self):
        for handle in self.files.values():
            handle.close()
        self.files.clear()

    def tile(self, name):
        tile = empty_tile()
        with (self.directory / name).open(encoding="utf-8") as records:
            for line in records:
                kind, key, value, extra = json.loads(line)
                tile[kind][str(key)] = value
                tile["points"].update(extra.get("points", {}))
        return tile


def read_osm(filtered, spool):
    with tempfile.TemporaryFile(dir=spool.directory) as errors, subprocess.Popen(
        ["osmium", "cat", str(filtered), "-f", "opl"], stdout=subprocess.PIPE,
        stderr=errors, text=True, encoding="utf-8",
    ) as process:
        nodes = NodeIndex(spool.directory / "nodes.sqlite")
        try:
            for line in process.stdout:
                obj, object_id, values, tags = opl_record(line)
                kind = place_kind(tags)
                if obj == "n" and values.get("x") and values.get("y"):
                    point = round(float(values["y"]) * 1e7), round(float(values["x"]) * 1e7)
                    entrance = nodes.add(object_id, point, tags)
                    if kind:
                        place = make_place(tags, kind, point, entrances=(point,) if entrance else ())
                        if place is not None:
                            write_place(spool, f"n{object_id}", place, point)
                elif obj == "w":
                    read_way(spool, nodes, object_id, values, tags, kind)
        except BaseException:
            process.terminate()
            raise
        finally:
            nodes.close()
        if process.wait():
            errors.seek(0)
            raise ValueError(errors.read().decode("utf-8", errors="replace").strip() or "osmium cat failed")


def read_way(spool, nodes, object_id, values, tags, kind):
    street = street_allowed(tags)
    building = tags.get("building") not in (None, "no")
    if not (street or building or kind):
        return
    refs = [int(ref[1:]) for ref in values.get("N", "").split(",") if ref]
    records = [nodes.lookup(ref) for ref in refs]
    if len(refs) < 2 or None in records:
        return
    points = [record[:2] for record in records]
    entrances = [record[:2] for record in records if record[2]]
    if street:
        write_street(spool, object_id, refs, points, {key: tags[key] for key in WAY_TAGS if key in tags})
    if building or kind:
        box = envelope(points)
        if building and len(refs) >= 4 and refs[0] == refs[-1]:
            spool.write(footprint_tiles(box), "buildings", object_id,
                        {"outline": [coordinate(p) for p in points[:-1]], "entrances": entrances})
        else:
            building = False
        if kind:
            write_area_place(spool, f"w{object_id}", tags, kind, box, entrances, object_id if building else None)


def write_street(spool, object_id, refs, points, tags):
    # Duplicate only segments touching multiple tiles. Both copies protect both endpoints.
    runs = defaultdict(list)
    last = {}
    borders = defaultdict(set)
    coordinates = dict(zip(refs, points))
    for i, (a, b) in enumerate(zip(points, points[1:])):
        tiles = segment_tiles(a, b)
        for tile in tiles:
            if last.get(tile) == i - 1:
                runs[tile][-1].append(refs[i + 1])
            else:
                runs[tile].append(refs[i:i + 2])
            last[tile] = i
            if len(tiles) > 1:
                borders[tile].update(refs[i:i + 2])
    for tile, segments in runs.items():
        spool.write({tile}, "ways", object_id,
                    {"runs": segments, "border": sorted(borders[tile]), "tags": tags},
                    points={ref: coordinate(coordinates[ref]) for ref in {ref for run in segments for ref in run}})


def write_place(spool, key, place, point):
    spool.write({tile_index(*point)}, "places", key, place)
    for index, box in enumerate(target_boxes(place)):
        spool.write(footprint_tiles(box), "targets", f"{key}:{index}", box)


def write_area_place(spool, key, tags, kind, box, entrances=(), building=None):
    south, west, north, east = box
    center = ((south + north) // 2, wrap((west + east) // 2))
    place = make_place(tags, kind, center, box, entrances, building)
    if place is not None:
        write_place(spool, key, place, center)


def read_relations(filtered, directory, spool):
    # Export multipolygon POIs after limiting candidates to relations and their members.
    relations = directory / "relations.osm.pbf"
    subprocess.run(["osmium", "tags-filter", str(filtered), *("r/" + f for f in POI_FILTERS),
                    "-o", str(relations)], check=True)
    config = directory / "export.json"
    config.write_text(json.dumps({"attributes": {"type": True, "id": True}}), encoding="utf-8")
    features = directory / "places.geojsonseq"
    subprocess.run(["osmium", "export", str(relations), "--geometry-types=polygon", "-c", str(config),
                    "-i", "sparse_file_array", "-f", "geojsonseq", "-o", str(features)],
                   env={**os.environ, "TMPDIR": str(directory)}, check=True)
    with features.open(encoding="utf-8") as source:
        for line in source:
            feature = json.loads(line.lstrip("\x1e"))
            tags = feature["properties"]
            if tags.get("@type") != "relation" or not (kind := place_kind(tags)):
                continue
            geometry = feature["geometry"]
            polygons = geometry["coordinates"]
            if geometry["type"] == "Polygon":
                polygons = [polygons]
            points = [(round(lat * 1e7), round(lon * 1e7))
                      for polygon in polygons for lon, lat in polygon[0]]
            if points:
                write_area_place(spool, f"r{tags['@id']}", tags, kind, envelope(points))


def json_bytes(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def atomic_write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        temp = Path(file.name)
        try:
            file.write(data)
            file.close()
            temp.replace(path)
        finally:
            temp.unlink(missing_ok=True)


def read_json(path):
    return json.loads(path.read_bytes())


def empty_tile():
    return {key: {} for key in ("points", "ways", "places", "buildings", "targets")}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def stage_region(pbf, out, region, force):
    root = out / ".regions" / region
    index_path = root / "index.json"
    stat = pbf.stat()
    source = [str(pbf.resolve()), stat.st_size, stat.st_mtime_ns]
    previous = read_json(index_path) if index_path.exists() else None
    # An interrupted process can leave a partial extraction. No index points at it.
    for partial in root.glob("stage-*"):
        if partial.is_dir():
            shutil.rmtree(partial)
    if previous and previous["source"] == source and not force:
        print(f"{region}: resumed ({len(previous['tiles']):,} tiles)", flush=True)
        return

    print(f"{region}: extracting", flush=True)
    stamp = subprocess.check_output(
        ["osmium", "fileinfo", "-g", "header.option.osmosis_replication_timestamp", str(pbf)], text=True
    ).strip() or None
    root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=root, prefix="stage-") as temporary:
        directory = Path(temporary)
        filtered = directory / "filtered.osm.pbf"
        subprocess.run(
            ["osmium", "tags-filter", str(pbf), "w/highway=" + ",".join(sorted(HIGHWAYS)),
             *("nwr/" + f for f in POI_FILTERS), "n/entrance", "w/building", "-o", str(filtered)],
            check=True,
        )
        spool = TileSpool(directory)
        try:
            read_osm(filtered, spool)
            read_relations(filtered, directory, spool)
        finally:
            spool.close()
        if not spool.names:
            raise ValueError(f"{region}: OSM extract produced no tiles")
        blobs = root / "tiles"
        tiles = {}
        for name in sorted(spool.names):
            tile = spool.tile(name)
            data = gzip.compress(json_bytes(tile), compresslevel=1, mtime=0)
            sha = digest(data)
            path = blobs / (sha + ".json.gz")
            if not path.exists():
                atomic_write(path, data)
            tiles[name] = sha
        snapshot = {"source": source, "osmTimestamp": stamp, "tiles": tiles}
        atomic_write(index_path, json_bytes(snapshot))
        live = set(tiles.values())
        for file in blobs.glob("*.json.gz"):
            if file.name.removesuffix(".json.gz") not in live:
                file.unlink()
    print(f"{region}: staged {len(tiles):,} tiles", flush=True)


def publish_tile(out, name, paths):
    tile = empty_tile()
    for path in paths:
        with gzip.open(path, "rt", encoding="utf-8") as file:
            incoming = json.load(file)
        for key in tile:
            tile[key].update(incoming[key])
    if not (tile["ways"] or tile["places"] or tile["buildings"]):
        return None
    encoded = encode(tile, name)
    if not (encoded["ways"] or encoded["places"] or encoded["buildings"]):
        return None
    raw = json_bytes(encoded)
    data = lzma.compress(raw, format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32, preset=3)
    if max(len(data), len(raw)) > MAX_TILE_BYTES:
        raise ValueError(f"Tile {name} exceeds 50 MiB")
    sha = digest(data)
    path = out / "tiles" / name / (sha + ".json.xz")
    if not path.exists():
        atomic_write(path, data)
    return {"bytes": len(data), "sha256": sha}


def publish(out, snapshots, pool, jobs):
    contributors = defaultdict(list)
    ordered = sorted(snapshots, key=lambda region: (snapshots[region]["osmTimestamp"] or "", region))
    for region in ordered:
        for name, sha in snapshots[region]["tiles"].items():
            contributors[name].append((region, sha))
    cache_path = out / ".published-v2.json"
    prior = read_json(cache_path) if cache_path.exists() else {}
    current = {}
    pending = {}
    names = sorted(contributors)
    print(f"Merging {len(names):,} candidate tiles", flush=True)

    def finish():
        for future in as_completed(pending):
            name, signature = pending[future]
            current[name] = [signature, future.result()]
        pending.clear()

    for name in names:
        sources = contributors[name]
        signature = digest(json_bytes(sources))
        old = prior.get(name)
        if old and old[0] == signature:
            entry = old[1]
            if entry is None or (out / "tiles" / name / (entry["sha256"] + ".json.xz")).is_file():
                current[name] = old
                continue
        paths = [out / ".regions" / region / "tiles" / (sha + ".json.gz") for region, sha in sources]
        pending[pool.submit(publish_tile, out, name, paths)] = (name, signature)
        if len(pending) >= jobs * 4:
            finish()
            if len(current) // 1000 != (len(current) - jobs * 4) // 1000:
                print(f"Merged {len(current):,}/{len(names):,} tiles", flush=True)
    finish()
    tiles = {name: entry for name, (_, entry) in current.items() if entry is not None}
    dates = [snapshot["osmTimestamp"] for snapshot in snapshots.values()]
    write_manifests(out, tiles, sorted(snapshots), min(dates) if all(dates) else None)
    atomic_write(cache_path, json_bytes(current))
    return tiles


def write_manifests(out, tiles, regions, stamp):
    shards = defaultdict(dict)
    for name, entry in tiles.items():
        shards[cell_id(name)][name] = entry
    cells = {}
    for cell, entries in shards.items():
        data = json_bytes({"tiles": entries})
        sha = digest(data)
        path = out / "cells" / cell / (sha + ".json")
        if not path.exists():
            atomic_write(path, data)
        cells[cell] = {"sha256": sha, "bytes": len(data)}
    root = {"version": 2, "osmTimestamp": stamp, "regions": regions, "cells": cells}
    path = out / "manifest.json"
    if path.exists():
        previous = read_json(path)
        previous.pop("generatedAt", None)
        if previous == root:
            return
    root["generatedAt"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    atomic_write(path, json_bytes(root) + b"\n")


def region_id(pbf):
    return pbf.name.removesuffix(".osm.pbf").removesuffix("-latest")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    inputs = parser.add_mutually_exclusive_group(required=True)
    inputs.add_argument("--pbf", type=Path)
    inputs.add_argument("--pbf-dir", type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--region", help="Region ID override for --pbf")
    parser.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 1) - 2))
    parser.add_argument("--force", action="store_true", help="Re-extract the selected input files")
    args = parser.parse_args()
    if args.jobs < 1 or (args.region and args.pbf_dir):
        parser.error("Use positive --jobs and specify --region only with --pbf")
    files = [args.pbf] if args.pbf else sorted(args.pbf_dir.glob("*.osm.pbf"))
    selected = {args.region or region_id(pbf): pbf for pbf in files}
    if not selected or len(selected) != len(files):
        parser.error("Expected one or more .osm.pbf files with unique region IDs")
    if any(not re.fullmatch(r"[A-Za-z0-9_-]+", name) for name in selected):
        parser.error("Region IDs must contain only letters, digits, underscores, and hyphens")
    out = args.out.resolve()
    try:
        out.mkdir(parents=True, exist_ok=True)
        with (out / ".build.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if (out / "manifest.json").exists() and read_json(out / "manifest.json")["version"] != 2:
                raise ValueError("Use a fresh output directory for v2")
            with ProcessPoolExecutor(max_workers=args.jobs) as pool:
                tasks = [pool.submit(stage_region, pbf, out, region, args.force)
                         for region, pbf in selected.items()]
                for task in as_completed(tasks):
                    task.result()
                # Retain previously built regions when adding or replacing a subset.
                snapshots = {path.parent.name: read_json(path) for path in (out / ".regions").glob("*/index.json")}
                tiles = publish(out, snapshots, pool, args.jobs)
    except (OSError, ValueError, sqlite3.Error, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Build failed: {error}\n")

    total = sum(tile["bytes"] for tile in tiles.values())
    biggest = max(tiles, key=lambda name: tiles[name]["bytes"], default=None)
    print(f"{len(tiles):,} tiles, {total:,} compressed bytes")
    if biggest is not None:
        print(f"Largest tile: {biggest} ({tiles[biggest]['bytes']:,} bytes)")
    cells = len({cell_id(name) for name in tiles})
    print(f"{len(tiles) + cells + 1:,} public objects ({cells:,} cell manifests, one root)")


if __name__ == "__main__":
    main()
