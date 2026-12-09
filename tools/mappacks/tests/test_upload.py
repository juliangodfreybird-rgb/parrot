import hashlib
from pathlib import Path
import tempfile
import unittest

from build import json_bytes
from upload import EMPTY_HASH, publish, sign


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
