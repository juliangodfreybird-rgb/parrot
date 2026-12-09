#!/usr/bin/env python3
"""Build static Parrot map packs from an OSM extract."""
import argparse
from array import array
from bisect import bisect_left
from collections import OrderedDict
from datetime import datetime, timezone
import fcntl
from fractions import Fraction
import gzip
import hashlib
import json
from math import cos, radians
from pathlib import Path
import re
import subprocess
import tempfile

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


def way_tiles(points):
    return set().union(*(segment_tiles(a, b) for a, b in zip(points, points[1:])))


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
    """Compact sorted node IDs and coordinates from the node section of the PBF."""
    def __init__(self):
        self.ids = array("q")
        self.latitudes = array("i")
        self.longitudes = array("i")
        self.entrances = set()

    def add(self, node_id, point, tags):
        if self.ids and node_id <= self.ids[-1]:
            raise ValueError("OSM extract must have nodes sorted by ID")
        self.ids.append(node_id)
        self.latitudes.append(point[0])
        self.longitudes.append(point[1])
        if ("entrance" in tags and tags["entrance"] not in ("no", "exit")
                and tags.get("access") not in ("no", "private")):
            self.entrances.add(node_id)

    def get(self, node_id):
        index = bisect_left(self.ids, node_id)
        if index < len(self.ids) and self.ids[index] == node_id:
            return self.latitudes[index], self.longitudes[index]
        return None


class TileSpool:
    """Stage per-feature records on disk so only one tile is assembled at a time."""
    def __init__(self, directory):
        self.directory = directory
        self.files = OrderedDict()
        self.bboxes = {}

    def write(self, tiles, kind, key, value, **extra):
        line = json.dumps([kind, key, value, extra], ensure_ascii=False, separators=(",", ":")) + "\n"
        for lat, lon in tiles:
            name = tile_id((lat, lon))
            self.bboxes[name] = [lat / 10, lon / 10, (lat + 1) / 10, (lon + 1) / 10]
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
        tile = {"points": {}, "ways": {}, "places": {}, "buildings": {}}
        with (self.directory / name).open(encoding="utf-8") as records:
            for line in records:
                kind, key, value, extra = json.loads(line)
                tile[kind][str(key)] = value
                tile["points"].update(extra.get("points", {}))
        return tile


def read_osm(filtered, spool):
    nodes = NodeIndex()
    # OPL keeps node references and lets bridges crossing at different levels retain distinct IDs.
    with tempfile.TemporaryFile() as errors, subprocess.Popen(
        ["osmium", "cat", str(filtered), "-f", "opl"], stdout=subprocess.PIPE,
        stderr=errors, text=True, encoding="utf-8",
    ) as process:
        try:
            for line in process.stdout:
                obj, object_id, values, tags = opl_record(line)
                kind = place_kind(tags)
                if obj == "n" and values.get("x") and values.get("y"):
                    point = round(float(values["y"]) * 1e7), round(float(values["x"]) * 1e7)
                    nodes.add(object_id, point, tags)
                    if kind:
                        place = make_place(tags, kind, point, entrances=(point,) if object_id in nodes.entrances else ())
                        if place is not None:
                            spool.write({tile_index(*point)}, "places", f"n{object_id}", place)
                elif obj == "w":
                    read_way(spool, nodes, object_id, values, tags, kind)
        except BaseException:
            process.terminate()
            raise
        if process.wait():
            errors.seek(0)
            raise ValueError(errors.read().decode("utf-8", errors="replace").strip() or "osmium cat failed")


def read_way(spool, nodes, object_id, values, tags, kind):
    street = street_allowed(tags)
    building = tags.get("building") not in (None, "no")
    if not (street or building or kind):
        return
    refs = [int(ref[1:]) for ref in values.get("N", "").split(",") if ref]
    points = [nodes.get(ref) for ref in refs]
    if len(refs) < 2 or None in points:
        return
    if street:
        way = {"id": object_id, "nodes": refs, "tags": {key: tags[key] for key in WAY_TAGS if key in tags}}
        spool.write(way_tiles(points), "ways", object_id, way,
                    points={str(ref): coordinate(point) for ref, point in zip(refs, points)})
    if building or kind:
        box = envelope(points)
        if building and len(refs) >= 4 and refs[0] == refs[-1]:
            spool.write(footprint_tiles(box), "buildings", object_id,
                        {"id": object_id, "outline": [coordinate(p) for p in points[:-1]]})
        else:
            building = False
        if kind:
            entrances = [point for ref, point in zip(refs, points) if ref in nodes.entrances]
            write_area_place(spool, f"w{object_id}", tags, kind, box, entrances, object_id if building else None)


def write_area_place(spool, key, tags, kind, box, entrances=(), building=None):
    south, west, north, east = box
    center = ((south + north) // 2, wrap((west + east) // 2))
    place = make_place(tags, kind, center, box, entrances, building)
    if place is not None:
        spool.write({tile_index(*center)}, "places", key, place)


def read_relations(filtered, directory, spool):
    # Export multipolygon POIs after limiting candidates to relations and their members.
    relations = directory / "relations.osm.pbf"
    subprocess.run(["osmium", "tags-filter", str(filtered), *("r/" + f for f in POI_FILTERS),
                    "-o", str(relations)], check=True)
    config = directory / "export.json"
    config.write_text(json.dumps({"attributes": {"type": True, "id": True}}), encoding="utf-8")
    features = directory / "places.geojsonseq"
    subprocess.run(["osmium", "export", str(relations), "--geometry-types=polygon", "-c", str(config),
                    "-f", "geojsonseq", "-o", str(features)], check=True)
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


def publish(out, region, stamp, spool):
    # Local per-region snapshots allow replacement of a region, including deletions, while
    # keeping the union of overlapping states. The public manifest commits the combined tiles.
    manifest_path = out / "manifest.json"
    prior = {}
    old = {"version": 1, "tiles": {}, "regions": []}
    if manifest_path.exists():
        previous_bytes = manifest_path.read_bytes()
        old = json.loads(previous_bytes)
        previous_hash = hashlib.sha256(previous_bytes).hexdigest()
        index_path = out / ".regions" / "indexes" / (previous_hash + ".json")
        if old["version"] != 1 or not index_path.exists():
            raise ValueError("Keep the builder's .regions directory with the existing manifest to merge regions")
        prior = read_json(index_path)
    current = {}
    for name in sorted(spool.bboxes):
        data = gzip.compress(json_bytes(spool.tile(name)), mtime=0)
        digest = hashlib.sha256(data).hexdigest()
        path = out / ".regions" / "tiles" / (digest + ".json.gz")
        if not path.exists():
            atomic_write(path, data)
        current[name] = {"sha256": digest, "bbox": spool.bboxes[name]}

    affected = set(current) | set(prior.get(region, {}).get("tiles", {}))
    snapshots = {**prior, region: {"osmTimestamp": stamp, "tiles": current}}
    ordered = sorted(snapshots.values(), key=lambda snapshot: snapshot["osmTimestamp"] or "")
    tiles = old["tiles"]
    for name in sorted(affected):
        merged = {"points": {}, "ways": {}, "places": {}, "buildings": {}}
        bbox = None
        for snapshot in ordered:
            entry = snapshot["tiles"].get(name)
            if entry is None:
                continue
            bbox = entry["bbox"]
            path = out / ".regions" / "tiles" / (entry["sha256"] + ".json.gz")
            with gzip.open(path, "rt", encoding="utf-8") as file:
                tile = json.load(file)
            for key in merged:
                merged[key].update(tile[key])
        if bbox is None:
            tiles.pop(name, None)
            continue
        town = {key: list(merged[key].values()) for key in ("ways", "places", "buildings")}
        # Codable encodes dictionaries with Int64 keys as alternating keys and values.
        town["points"] = [item for key, value in sorted(merged["points"].items(), key=lambda pair: int(pair[0]))
                          for item in (int(key), value)]
        raw = json_bytes({"version": 1, "town": town})
        compressed = gzip.compress(raw, mtime=0)
        if max(len(compressed), len(raw)) > MAX_TILE_BYTES:
            raise ValueError(f"Tile {name} exceeds 50 MiB")
        digest = hashlib.sha256(compressed).hexdigest()
        path = out / "tiles" / name / (digest + ".json.gz")
        if not path.exists():
            atomic_write(path, compressed)
        tiles[name] = {"bytes": len(compressed), "sha256": digest, "bbox": bbox}

    dates = [snapshot["osmTimestamp"] for snapshot in ordered]
    manifest = {
        "version": 1, "generatedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "osmTimestamp": min(dates) if all(dates) else None, "regions": sorted(snapshots), "tiles": tiles,
    }
    manifest_bytes = json_bytes(manifest) + b"\n"
    manifest_hash = hashlib.sha256(manifest_bytes).hexdigest()
    index_path = out / ".regions" / "indexes" / (manifest_hash + ".json")
    atomic_write(index_path, json_bytes(snapshots))
    atomic_write(manifest_path, manifest_bytes)
    return len(tiles)


def build(pbf, out, region):
    stamp = subprocess.check_output(
        ["osmium", "fileinfo", "-g", "header.option.osmosis_replication_timestamp", str(pbf)], text=True
    ).strip() or None
    with tempfile.TemporaryDirectory(prefix="parrot-mappacks-") as temporary:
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
        if not spool.bboxes:
            raise ValueError("OSM extract produced no tiles")
        out.mkdir(parents=True, exist_ok=True)
        with (out / ".build.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            return publish(out, region, stamp, spool)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pbf", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--region", help="Region ID for this extract (defaults to the PBF filename stem)")
    args = parser.parse_args()
    region = args.region or args.pbf.name.removesuffix(".osm.pbf").removesuffix("-latest")
    try:
        count = build(args.pbf, args.out, region)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Build failed: {error}\n")
    print(f"Built map packs with {count} tiles in {args.out}")


if __name__ == "__main__":
    main()
