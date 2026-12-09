"""Encode one merged Parrot v2 tile. All wire code tables are append-only."""
from bisect import bisect_left, bisect_right
from collections import Counter
from math import cos, hypot, radians

HIGHWAY_CODES = (
    "", "bridleway", "cycleway", "footway", "living_street", "path", "pedestrian",
    "primary", "primary_link", "residential", "secondary", "secondary_link", "service",
    "steps", "tertiary", "tertiary_link", "track", "unclassified",
)
SERVICE_CODES = ("", "other", "driveway", "parking_aisle", "drive-through", "emergency_access",
                 "alley", "parking", "drive_through")
ACCESS_CODES = ("", "yes", "designated", "permissive", "official", "no", "private", "other")
METERS_PER_UNIT = 111_195 / 1e7
TURN = 3_600_000_000
INDOOR_KINDS = {"café", "restaurant", "shop", "bakery", "ice cream shop", "pharmacy", "library", "museum"}


def grid_origin(name):
    lat, lon = name.split("_")
    return (round(float(lat[1:]) * (-1e7 if lat[0] == "s" else 1e7)),
            round(float(lon[1:]) * (-1e7 if lon[0] == "w" else 1e7)))


def cell_id(name):
    lat, lon = (value // 10_000_000 for value in grid_origin(name))
    return f"{'s' if lat < 0 else 'n'}{abs(lat)}_{'w' if lon < 0 else 'e'}{abs(lon)}"


def wrap(lon):
    return (lon + TURN // 2) % TURN - TURN // 2


def osm_point(point):
    return round(point["latitude"] * 1e7), round(point["longitude"] * 1e7)


def target_boxes(place):
    """Entry searches go up to 80 m with an entrance and 25 m from the POI itself."""
    if place["kind"] not in INDOOR_KINDS:
        return []
    points = [(place["coordinate"], 25)]
    if "entrance" in place:
        points.append((place["entrance"], 80))
    boxes = []
    for coordinate, distance in points:
        lat, lon = osm_point(coordinate)
        pad_lat = int(distance / METERS_PER_UNIT) + 10
        scale = cos(radians(min(90, (abs(lat) + pad_lat) / 1e7)))
        pad_lon = min(TURN // 2, int(pad_lat / max(scale, 1e-9)))
        boxes.append((lat - pad_lat, lon - pad_lon, lat + pad_lat, lon + pad_lon))
    return boxes


def simplify(points, tolerance, pins=(), max_span=None):
    """Return retained indices, splitting Douglas–Peucker at protected vertices."""
    lat, lon = points[0]
    scale_x = cos(radians(lat / 1e7)) * METERS_PER_UNIT
    xy = [(wrap(x - lon) * scale_x, (y - lat) * METERS_PER_UNIT) for y, x in points]
    keep = {0, len(points) - 1, *pins}
    if max_span is not None:
        length = 0
        for i, ((x, y), (next_x, next_y)) in enumerate(zip(xy, xy[1:])):
            step = hypot(next_x - x, next_y - y)
            if length + step > max_span:
                keep.add(i)
                length = 0
            length += step
    ordered = sorted(keep)
    work = list(zip(ordered, ordered[1:]))
    while work:
        start, end = work.pop()
        if end <= start + 1:
            continue
        x, y = xy[start]
        dx, dy = xy[end][0] - x, xy[end][1] - y
        length2 = dx * dx + dy * dy
        worst = tolerance * tolerance
        pivot = None
        for i in range(start + 1, end):
            px, py = xy[i][0] - x, xy[i][1] - y
            t = min(1, max(0, (px * dx + py * dy) / length2)) if length2 else 0
            distance2 = (px - t * dx)**2 + (py - t * dy)**2
            if distance2 > worst:
                pivot, worst = i, distance2
        if pivot is not None:
            keep.add(pivot)
            work.extend(((start, pivot), (pivot, end)))
    return sorted(keep)


def deltas(points, origin):
    lat, lon = (round(v / 10) for v in origin)
    values = []
    for point in points:
        next_lat, next_lon = (round(v / 10) for v in point)
        values.extend((next_lat - lat, wrap((next_lon - lon) * 10) // 10))
        lat, lon = next_lat, next_lon
    return values


def encode(tile, name):
    origin = grid_origin(name)
    ways = tile["ways"]
    points = {int(key): osm_point(value) for key, value in tile["points"].items()}
    uses = Counter(node for way in ways.values() for run in way["runs"] for node in run)
    border = {node for way in ways.values() for node in way["border"]}
    indices = {}
    strings = {"": 0}
    roads = []
    for _, way in sorted(ways.items(), key=lambda pair: int(pair[0])):
        tags = way["tags"]
        name_index = strings.setdefault(tags.get("name", ""), len(strings))
        flags = int(tags.get("tunnel") == "yes") | (int(tags.get("footway") == "sidewalk") << 1)
        tag_codes = [HIGHWAY_CODES.index(tags["highway"]), name_index,
                     code(tags, "service", SERVICE_CODES), code(tags, "access", ACCESS_CODES),
                     code(tags, "foot", ACCESS_CODES), code(tags, "bicycle", ACCESS_CODES), flags]
        for run in way["runs"]:
            protected = [i for i, node in enumerate(run) if uses[node] > 1 or node in border]
            kept = simplify([points[node] for node in run], 0.75, protected, max_span=35)
            roads.append([tag_codes, [indices.setdefault(run[i], len(indices)) for i in kept]])
    borders = [[index, node] for node, index in indices.items() if node in border]
    places = [dict(place) for _, place in sorted(tile["places"].items())]
    buildings, building_ids = encode_buildings(tile, places, origin)
    for place in places:
        local_id = building_ids.get(str(place.pop("buildingID", "")))
        if local_id is not None:
            place["buildingID"] = local_id
    return {"version": 2, "points": deltas((points[node] for node in indices), origin),
            "border": borders, "strings": list(strings), "ways": roads, "places": places,
            "buildings": buildings}


def code(tags, key, table):
    value = tags.get(key, "")
    return table.index(value if value in table else "other")


def encode_buildings(tile, places, origin):
    targets = sorted(tuple(box) for box in tile["targets"].values())
    latitudes = [box[0] for box in targets]
    max_height = max((box[2] - box[0] for box in targets), default=0)
    owned = {str(place["buildingID"]) for place in places if "buildingID" in place}
    rings, ids = [], {}
    for key, building in sorted(tile["buildings"].items()):
        points = [osm_point(point) for point in building["outline"]]
        south, north = min(p[0] for p in points), max(p[0] for p in points)
        base = points[0][1]
        west, east = min(wrap(p[1] - base) for p in points), max(wrap(p[1] - base) for p in points)
        lo = bisect_left(latitudes, south - max_height)
        hi = bisect_right(latitudes, north)
        if key not in owned and not any(
            top >= south and intervals_overlap(west, east, wrap(left - base), right - left)
            for _, left, top, right in targets[lo:hi]
        ):
            continue
        closed = points + points[:1]
        pins = [i for i, p in enumerate(points) if list(p) in building.get("entrances", ())]
        kept = simplify(closed, 0.5, pins)[:-1]
        ring = [points[i] for i in kept] if len(kept) >= 3 else points
        ids[key] = len(rings)
        rings.append(deltas(ring, origin))
    return rings, ids


def intervals_overlap(west, east, start, width):
    return any(west <= left + width and left <= east for left in (start - TURN, start, start + TURN))
