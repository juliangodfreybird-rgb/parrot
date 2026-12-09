#!/usr/bin/env python3
"""Publish map packs to an R2 bucket using credentials from macOS Keychain."""
import argparse
from datetime import datetime, timezone
import hashlib
import hmac
import json
from pathlib import Path
import re
import subprocess
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

EMPTY_HASH = hashlib.sha256(b"").hexdigest()
DIGEST = re.compile(r"[a-f0-9]{64}")
TILE_ID = re.compile(r"[ns][0-9]{1,2}\.[0-9]_[ew][0-9]{1,3}\.[0-9]")


def sign(method, path, headers, payload_hash, date, access_key, secret, region="auto"):
    """Sign a request with a canonical URI and no query parameters."""
    headers = {name.lower(): " ".join(value.split()) for name, value in headers.items()}
    headers["x-amz-content-sha256"] = payload_hash
    headers["x-amz-date"] = date
    names = sorted(headers)
    signed_headers = ";".join(names)
    canonical_headers = "".join(f"{name}:{headers[name]}\n" for name in names)
    canonical = "\n".join((method, path, "", canonical_headers, signed_headers, payload_hash))
    scope = f"{date[:8]}/{region}/s3/aws4_request"
    canonical_hash = hashlib.sha256(canonical.encode()).hexdigest()
    to_sign = f"AWS4-HMAC-SHA256\n{date}\n{scope}\n{canonical_hash}"
    key = ("AWS4" + secret).encode()
    for field in (date[:8], region, "s3", "aws4_request"):
        key = hmac.digest(key, field.encode(), "sha256")
    signature = hmac.new(key, to_sign.encode(), "sha256").hexdigest()
    headers["authorization"] = (f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
                                f"SignedHeaders={signed_headers}, Signature={signature}")
    return headers


def keychain(account):
    result = subprocess.run(
        ["security", "find-generic-password", "-s", "parrot-r2", "-a", account, "-w"],
        capture_output=True, text=True, check=False,
    )
    if result.returncode or not result.stdout.strip():
        raise ValueError(f"Missing Keychain entry parrot-r2 for {account}")
    return result.stdout.rstrip("\r\n")


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class Bucket:
    def __init__(self, endpoint, access_key, secret):
        endpoint_error = "The Keychain endpoint must use https://<account>.r2.cloudflarestorage.com/<bucket>"
        try:
            parts = urlsplit(endpoint)
        except ValueError:
            raise ValueError(endpoint_error) from None
        if (parts.scheme != "https" or not re.fullmatch(r"[a-zA-Z0-9.:-]+", parts.netloc)
                or parts.query or parts.fragment or not re.fullmatch(r"/[a-z0-9][a-z0-9-]*/?", parts.path)):
            raise ValueError(endpoint_error)
        if not re.fullmatch(r"[a-zA-Z0-9]+", access_key):
            raise ValueError("Invalid R2 access key ID in Keychain")
        self.host = parts.netloc
        self.bucket_path = parts.path.rstrip("/")
        self.access_key = access_key
        self.secret = secret
        self.opener = build_opener(NoRedirect())

    def request(self, method, key, body=None, headers=None, digest=EMPTY_HASH):
        path = quote(self.bucket_path + "/" + key, safe="/-_.~")
        timestamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        signed = sign(method, path, {"host": self.host, **(headers or {})}, digest, timestamp,
                      self.access_key, self.secret)
        request = Request(f"https://{self.host}{path}", data=body, headers=signed, method=method)
        try:
            with self.opener.open(request, timeout=60) as response:
                return response.headers
        except HTTPError as error:
            with error:
                if method == "HEAD" and error.code == 404:
                    return None
                raise ValueError(f"R2 {method} failed for {key} (HTTP {error.code})") from None
        except (URLError, OSError):
            raise ValueError(f"R2 {method} failed for {key} (connection error)") from None

    def upload(self, key, body, content_type, max_age, digest):
        current = self.request("HEAD", key)
        if (current is not None and current.get("x-amz-meta-sha256") == digest
                and current.get("Content-Length") == str(len(body))
                and current.get("Content-Type") == content_type
                and current.get("Cache-Control") == f"public, max-age={max_age}"):
            return False
        self.request("PUT", key, body, {
            "content-type": content_type,
            "cache-control": f"public, max-age={max_age}",
            "x-amz-meta-sha256": digest,
        }, digest)
        return True


def publish(directory, bucket):
    body = (directory / "manifest.json").read_bytes()
    manifest = json.loads(body)
    if manifest.get("version") != 1 or not isinstance(manifest.get("tiles"), dict):
        raise ValueError("Invalid map pack manifest")
    changed = 0
    for name, entry in sorted(manifest["tiles"].items()):
        digest = entry["sha256"]
        size = entry["bytes"]
        if (not TILE_ID.fullmatch(name) or not DIGEST.fullmatch(digest)
                or not isinstance(size, int) or not 0 < size <= 50 * 1024 * 1024):
            raise ValueError("Invalid tile entry in manifest")
        key = f"tiles/{name}/{digest}.json.gz"
        with (directory / key).open("rb") as file:
            tile = file.read(size + 1)
        if len(tile) != size or hashlib.sha256(tile).hexdigest() != digest:
            raise ValueError(f"Local checksum or size mismatch for tile {name}")
        # Keep gzip as the object's media type, with no Content-Encoding. The client
        # needs the original compressed bytes for verification before decompression.
        changed += bucket.upload(key, tile, "application/gzip", 86400, digest)
    changed += bucket.upload("manifest.json", body, "application/json", 300, hashlib.sha256(body).hexdigest())
    return changed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", required=True, type=Path)
    args = parser.parse_args()
    try:
        bucket = Bucket(keychain("endpoint"), keychain("access_key_id"), keychain("secret_access_key"))
        changed = publish(args.dir, bucket)
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.exit(1, f"Upload failed: {error}\n")
    print(f"Published map packs ({changed} files uploaded)")


if __name__ == "__main__":
    main()
