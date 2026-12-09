import gzip
import json
from pathlib import Path
import tempfile
import unittest

import build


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

    def test_two_tiles_share_full_way_and_real_node_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            spool = build.TileSpool(Path(directory))
            nodes = build.NodeIndex()
            nodes.add(20, (403_500_000, -747_500_000), {})
            nodes.add(21, (403_500_000, -746_500_000), {})
            try:
                build.read_way(spool, nodes, 11, {"N": "n20,n21"}, {"highway": "residential"}, None)
            finally:
                spool.close()
            self.assertEqual(set(spool.bboxes), {"n40.3_w74.8", "n40.3_w74.7"})
            self.assertEqual(spool.tile("n40.3_w74.8"), spool.tile("n40.3_w74.7"))
            self.assertEqual(spool.tile("n40.3_w74.7")["ways"]["11"]["nodes"], [20, 21])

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

    def test_region_updates_preserve_overlaps_and_remove_old_entries(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            out = root / "out"

            def publish(region, key, tiles):
                with tempfile.TemporaryDirectory(dir=root) as tmp:
                    spool = build.TileSpool(Path(tmp))
                    spool.write(tiles, "places", key, {"name": key})
                    spool.close()
                    build.publish(out, region, "2026-01-01T00:00:00Z", spool)

            publish("first", "a", {(0, 0), (0, 1)})
            publish("second", "b", {(0, 0)})
            publish("first", "c", {(0, 0)})
            manifest = json.loads((out / "manifest.json").read_bytes())
            self.assertEqual(manifest["regions"], ["first", "second"])
            self.assertEqual(list(manifest["tiles"]), ["n0.0_e0.0"])
            digest = manifest["tiles"]["n0.0_e0.0"]["sha256"]
            tile = out / "tiles" / "n0.0_e0.0" / (digest + ".json.gz")
            with gzip.open(tile) as file:
                places = json.load(file)["town"]["places"]
            self.assertEqual({place["name"] for place in places}, {"b", "c"})
