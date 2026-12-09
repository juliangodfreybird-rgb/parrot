import gzip
from concurrent.futures import ThreadPoolExecutor
import json
import lzma
from pathlib import Path
import tempfile
import unittest

import build
import format_v2


class GridTests(unittest.TestCase):
    def test_southwest_id_and_negative_floor(self):
        self.assertEqual(build.tile_id(build.tile_index(403_999_999, -746_000_001)), "n40.3_w74.7")
        self.assertEqual(build.tile_id(build.tile_index(-1, 0)), "s0.1_e0.0")

    def test_sparse_segment_covers_intermediate_tiles(self):
        self.assertEqual(
            build.segment_tiles((403_500_000, -747_500_000), (403_500_000, -744_500_000)),
            {(403, lon) for lon in range(-748, -744)},
        )

    def test_corner_and_boundary(self):
        self.assertEqual(build.segment_tiles((500_000, 500_000), (1_500_000, 1_500_000)),
                         {(0, 0), (0, 1), (1, 0), (1, 1)})
        self.assertEqual(build.segment_tiles((0, 500_000), (0, 1_500_000)),
                         {(-1, 0), (-1, 1), (0, 0), (0, 1)})

    def test_antimeridian(self):
        self.assertEqual(build.segment_tiles((1, 1_799_500_000), (1, -1_799_500_000)),
                         {(0, 1799), (0, -1800)})

    def test_border_key_is_stable_and_distinguishes_coincident_nodes(self):
        with tempfile.TemporaryDirectory() as directory:
            spool = build.TileSpool(Path(directory))
            nodes = build.NodeIndex()
            nodes.add(20, (403_500_000, -747_500_000), {})
            nodes.add(21, (403_500_000, -746_500_000), {})
            nodes.add(22, (403_500_000, -747_500_000), {})
            nodes.add(23, (403_500_100, -746_500_000), {})
            try:
                for way, refs in [(11, "n20,n21"), (12, "n22,n23")]:
                    build.read_way(spool, nodes, way, {"N": refs}, {"highway": "residential"}, None)
            finally:
                spool.close()
                nodes.close()
            self.assertEqual(spool.names, {"n40.3_w74.8", "n40.3_w74.7"})
            for name in spool.names:
                tile = format_v2.encode(spool.tile(name), name)
                self.assertEqual([node for _, node in tile["border"]], [20, 21, 22, 23])

    def test_simplification_preserves_junctions_and_endpoints(self):
        tile = build.empty_tile()
        points = [(11, 11), (21, 11), (32, 11), (42, 11), (52, 11), (32, 101)]
        tile["points"] = {str(i): build.coordinate(point) for i, point in enumerate(points)}
        tags = {"highway": "residential", "name": "Elm Street"}
        tile["ways"] = {
            "12": {"runs": [[0, 1, 2, 3, 4]], "border": [], "tags": tags},
            "13": {"runs": [[2, 5]], "border": [], "tags": tags},
        }
        encoded = format_v2.encode(tile, "n0.0_e0.0")
        self.assertEqual([row[1] for row in encoded["ways"]], [[0, 1, 2], [1, 3]])
        self.assertEqual(encoded["points"], [1, 1, 2, 0, 2, 0, -2, 9])
        self.assertEqual(encoded["strings"], ["", "Elm Street"])
        self.assertEqual(encoded["border"], [])
        raw = build.json_bytes(encoded)
        self.assertEqual(json.loads(lzma.decompress(lzma.compress(raw, check=lzma.CHECK_CRC32))), encoded)

    def test_buildings_respect_the_actual_entry_search_radius(self):
        tile = build.empty_tile()
        center = {"latitude": 0.05, "longitude": -0.0005}
        place = {"coordinate": center, "entrance": center, "kind": "bakery"}
        tile["targets"] = {"venue": format_v2.target_boxes(place)[1]}
        for key, lon in [("near", 0.0001), ("far", 0.002)]:
            tile["buildings"][key] = {"outline": [
                {"latitude": lat, "longitude": x}
                for lat, x in [(0.05, lon), (0.0501, lon), (0.05, lon + 0.0001)]
            ]}
        self.assertEqual(len(format_v2.encode(tile, "n0.0_e0.0")["buildings"]), 1)

    def test_mode_and_access_filters(self):
        self.assertTrue(build.street_allowed({"highway": "steps"}))
        self.assertFalse(build.street_allowed({"highway": "bridleway"}))
        self.assertTrue(build.street_allowed({"highway": "bridleway", "bicycle": "designated"}))
        self.assertTrue(build.street_allowed({"highway": "footway", "foot": "no", "bicycle": "yes"}))
        self.assertFalse(build.street_allowed({"highway": "footway", "foot": "no"}))
        self.assertFalse(build.street_allowed({"highway": "service", "service": "driveway", "foot": "yes"}))
        self.assertFalse(build.street_allowed({"highway": "residential", "access": "private", "foot": "yes"}))
        self.assertFalse(build.street_allowed({"highway": "residential", "motorroad": "yes"}))

    def test_opl_escaped_tags(self):
        self.assertEqual(build.opl_record("n10 x-74.7 y40.3 Tname=Joe%2c%s%20%Bakery,opening_hours=24/7\n")[3],
                         {"name": "Joe,s Bakery", "opening_hours": "24/7"})

    def test_region_updates_shard_and_preserve_overlaps(self):
        with tempfile.TemporaryDirectory() as directory, ThreadPoolExecutor() as pool:
            out = Path(directory)
            shared = "n0.0_e0.0"
            other = "s0.1_w0.1"

            def stage(region, version, entries):
                snapshots = {}
                for name, keys in entries.items():
                    tile = build.empty_tile()
                    tile["places"] = {key: {"name": label, "kind": "park"} for key, label in keys}
                    data = gzip.compress(build.json_bytes(tile), mtime=0)
                    sha = build.digest(data)
                    build.atomic_write(out / ".regions" / region / "tiles" / (sha + ".json.gz"), data)
                    snapshots[name] = sha
                return {"osmTimestamp": version, "tiles": snapshots}

            first = stage("first", "2026-01-01", {shared: [("a", "old"), ("b", "B")], other: [("c", "C")]})
            second = stage("second", "2026-01-02", {shared: [("a", "new"), ("d", "D")]})
            build.publish(out, {"first": first, "second": second}, pool, 2)
            manifest = build.read_json(out / "manifest.json")
            self.assertEqual(manifest["regions"], ["first", "second"])
            self.assertEqual(set(manifest["cells"]), {"n0_e0", "s1_w1"})
            self.assertEqual(manifest["osmTimestamp"], "2026-01-01")
            entry = manifest["cells"]["n0_e0"]
            shard = (out / "cells" / "n0_e0" / (entry["sha256"] + ".json")).read_bytes()
            self.assertEqual(build.digest(shard), entry["sha256"])
            self.assertEqual(len(shard), entry["bytes"])
            sha = json.loads(shard)["tiles"][shared]["sha256"]
            with lzma.open(out / "tiles" / shared / (sha + ".json.xz")) as file:
                places = json.load(file)["places"]
            self.assertEqual({place["name"] for place in places}, {"new", "B", "D"})

            removed = stage("first", "2026-01-03", {shared: [("b", "B")]})
            build.publish(out, {"first": removed, "second": second}, pool, 2)
            self.assertEqual(set(build.read_json(out / "manifest.json")["cells"]), {"n0_e0"})
