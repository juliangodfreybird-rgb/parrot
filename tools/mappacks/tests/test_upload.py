import hashlib
from pathlib import Path
import tempfile
import unittest

from build import json_bytes
from upload import EMPTY_HASH, RetryableUpload, publish, sign
from unittest.mock import patch


class UploadTests(unittest.TestCase):
    def test_aws_s3_get_object_example(self):
        # AWS S3 SigV4 example: GET /test.txt with Range bytes=0-9.
        # https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html
        headers = sign("GET", "/test.txt", {"Host": "examplebucket.s3.amazonaws.com", "Range": "bytes=0-9"},
                       EMPTY_HASH, "20130524T000000Z", "AKIAIOSFODNN7EXAMPLE",
                       "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", region="us-east-1")
        self.assertEqual(headers["authorization"],
                         "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, "
                         "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, "
                         "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")

    def test_upload_order_and_cache_headers(self):
        uploaded = []

        class FakeBucket:
            destination = "test-bucket"

            def upload(self, key, body, content_type, max_age, digest):
                uploaded.append((key, content_type, max_age))
                return True

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            body = b"example"
            name = "n40.3_w74.7"
            sha = hashlib.sha256(body).hexdigest()
            key = f"tiles/{name}/{sha}.json.gz"
            (root / key).parent.mkdir(parents=True)
            (root / key).write_bytes(body)
            manifest = {"version": 1, "tiles": {name: {"bytes": len(body), "sha256": sha}}}
            (root / "manifest.json").write_bytes(json_bytes(manifest))
            self.assertEqual(publish(root, FakeBucket()), 2)
            self.assertEqual(uploaded, [(key, "application/gzip", 86400), ("manifest.json", "application/json", 300)])
            uploaded.clear()
            (root / key).write_bytes(b"invalid")
            with self.assertRaisesRegex(ValueError, "checksum"):
                publish(root, FakeBucket())
            self.assertEqual(uploaded, [])

    def test_v2_uses_a_ledger_and_retries_before_publishing_the_root(self):
        calls = []

        class FakeBucket:
            destination = "test-bucket"

            def upload(self, key, body, content_type, max_age, digest):
                calls.append(key)
                if len(calls) == 1:
                    raise RetryableUpload("retry")

        with tempfile.TemporaryDirectory() as directory, patch("upload.time.sleep") as sleep:
            root = Path(directory)

            def write(key, data):
                sha = hashlib.sha256(data).hexdigest()
                path = root / key.format(sha=sha)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                return {"bytes": len(data), "sha256": sha}

            tile = write("tiles/n40.3_w74.7/{sha}.json.xz", b"tile")
            cell = write("cells/n40_w75/{sha}.json", json_bytes({"tiles": {"n40.3_w74.7": tile}}))
            write("manifest.json", json_bytes({"version": 2, "cells": {"n40_w75": cell}}))
            self.assertEqual(publish(root, FakeBucket()), 3)
            self.assertEqual(calls, [f"tiles/n40.3_w74.7/{tile['sha256']}.json.xz"] * 2
                             + [f"cells/n40_w75/{cell['sha256']}.json", "manifest.json"])
            sleep.assert_called_once()
            calls.clear()
            self.assertEqual(publish(root, FakeBucket()), 0)
            self.assertEqual(calls, [])

    def test_failed_batch_records_successful_tiles_and_leaves_root_unpublished(self):
        calls = []
        denied = "n40.3_w74.7"

        class FakeBucket:
            destination = "test-bucket"

            def upload(self, key, body, content_type, max_age, digest):
                calls.append(key)
                if denied and denied in key:
                    raise ValueError("denied")

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tiles = {}
            allowed = "n40.3_w74.8"
            for name in (denied, allowed):
                body = name.encode()
                sha = hashlib.sha256(body).hexdigest()
                path = root / "tiles" / name / (sha + ".json.gz")
                path.parent.mkdir(parents=True)
                path.write_bytes(body)
                tiles[name] = {"sha256": sha, "bytes": len(body)}
            (root / "manifest.json").write_bytes(json_bytes({"version": 1, "tiles": tiles}))
            with self.assertRaisesRegex(ValueError, "denied"):
                publish(root, FakeBucket())
            self.assertEqual(len(calls), 2)
            self.assertNotIn("manifest.json", calls)
            calls.clear()
            denied = None
            self.assertEqual(publish(root, FakeBucket()), 2)
            self.assertEqual(len(calls), 2)
            self.assertNotIn(allowed, calls[0])
            self.assertEqual(calls[1], "manifest.json")
