#!/usr/bin/env python3
"""Publish map packs to an R2 bucket using credentials from macOS Keychain."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
import hashlib
import hmac
import json
from pathlib import Path
import random
import re
import sqlite3
import subprocess
import time
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

from format_v2 import cell_id

EMPTY_HASH = hashlib.sha256(b"").hexdigest()
DIGEST = re.compile(r"[a-f0-9]{64}")
CELL_ID = re.compile(r"[ns][0-9]{1,2}_[ew][0-9]{1,3}")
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
                message = f"R2 {method} failed for {key} (HTTP {error.code})"
                if error.code in (408, 429) or 500 <= error.code < 600:
                    raise RetryableUpload(message) from None
                raise ValueError(message) from None
        except (URLError, OSError):
            raise RetryableUpload(f"R2 {method} failed for {key} (connection error)") from None

    @property
    def destination(self):
        return self.host + self.bucket_path

    def upload(self, key, body, content_type, max_age, digest):
        self.request("PUT", key, body, {
            "content-type": content_type,
            "cache-control": f"public, max-age={max_age}",
            "x-amz-meta-sha256": digest,
        }, digest)


class RetryableUpload(ValueError):
    pass


@dataclass(frozen=True)
class Object:
    key: str
    digest: str
    size: int
    content_type: str
    max_age: int = 86_400

    def read(self, directory):
        with (directory / self.key).open("rb") as file:
            body = file.read(self.size + 1)
        if len(body) != self.size or hashlib.sha256(body).hexdigest() != self.digest:
            raise ValueError(f"Local checksum or size mismatch for {self.key}")
        return body


def checked_entry(entry, limit):
    sha, size = entry["sha256"], entry["bytes"]
    if not DIGEST.fullmatch(sha) or type(size) is not int or not 0 < size <= limit:
        raise ValueError("Invalid checksum or size in manifest")
    return sha, size


def tile_objects(entries, version, cell=None):
    extension, content_type = ("json.xz", "application/x-xz") if version == 2 else ("json.gz", "application/gzip")
    for name, entry in sorted(entries.items()):
        if not TILE_ID.fullmatch(name) or (cell and cell_id(name) != cell):
            raise ValueError("Invalid tile ID in manifest")
        digest, size = checked_entry(entry, 50 * 1024 * 1024)
        yield Object(f"tiles/{name}/{digest}.{extension}", digest, size, content_type)


def plan(directory):
    body = (directory / "manifest.json").read_bytes()
    manifest = json.loads(body)
    root = Object("manifest.json", hashlib.sha256(body).hexdigest(), len(body), "application/json", 300)
    version = manifest.get("version")
    if version == 1:
        return list(tile_objects(manifest["tiles"], version)), [], root, body
    if version != 2:
        raise ValueError("Invalid map pack manifest")
    tiles, cells = [], []
    for name, entry in sorted(manifest["cells"].items()):
        if not CELL_ID.fullmatch(name):
            raise ValueError("Invalid cell ID in manifest")
        digest, size = checked_entry(entry, 64 * 1024)
        cell = Object(f"cells/{name}/{digest}.json", digest, size, "application/json")
        entries = json.loads(cell.read(directory))
        tiles.extend(tile_objects(entries["tiles"], version, name))
        cells.append(cell)
    return tiles, cells, root, body


def put(bucket, obj, body):
    for attempt in range(5):
        try:
            bucket.upload(obj.key, body, obj.content_type, obj.max_age, obj.digest)
            return
        except RetryableUpload:
            if attempt == 4:
                raise
            time.sleep((2 ** attempt) * 0.5 + random.uniform(0, 0.25))


def publish(directory, bucket):
    destination = bucket.destination

    def upload(obj, prior, body=None):
        if body is None:
            body = obj.read(directory)
        if prior == obj.digest:
            return 0
        put(bucket, obj, body)
        return 1

    with (directory / ".upload.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        tiles, cells, root, root_body = plan(directory)
        total = len(tiles) + len(cells) + 1
        print(f"{total:,} public objects ({len(tiles):,} tiles, {len(cells):,} cells, one root)", flush=True)
        with sqlite3.connect(directory / ".upload-ledger.sqlite3") as ledger:
            ledger.execute("""CREATE TABLE IF NOT EXISTS uploads
                           (destination TEXT, key TEXT, digest TEXT, PRIMARY KEY (destination, key))""")
            prior = dict(ledger.execute("SELECT key, digest FROM uploads WHERE destination = ?", (destination,)))

            def record(objects):
                with ledger:
                    ledger.executemany("INSERT OR REPLACE INTO uploads VALUES (?, ?, ?)",
                                       ((destination, obj.key, obj.digest) for obj in objects))

            changed = 0
            with ThreadPoolExecutor(max_workers=8) as pool:
                for phase in (tiles, cells):
                    for start in range(0, len(phase), 64):
                        batch = phase[start:start + 64]
                        tasks = {pool.submit(upload, obj, prior.get(obj.key)): obj for obj in batch}
                        uploaded = []
                        failed = None
                        for future in as_completed(tasks):
                            try:
                                if future.result():
                                    uploaded.append(tasks[future])
                            except (OSError, ValueError) as error:
                                if failed is None:
                                    failed = error
                        record(uploaded)
                        changed += len(uploaded)
                        if failed is not None:
                            raise failed
                        if start and start % 1024 == 0:
                            print(f"Checked {start:,}/{len(phase):,} objects in this phase", flush=True)
            if upload(root, prior.get(root.key), root_body):
                record([root])
                changed += 1
    return changed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", required=True, type=Path)
    args = parser.parse_args()
    try:
        bucket = Bucket(keychain("endpoint"), keychain("access_key_id"), keychain("secret_access_key"))
        changed = publish(args.dir, bucket)
    except (OSError, ValueError, TypeError, KeyError, sqlite3.Error) as error:
        parser.exit(1, f"Upload failed: {error}\n")
    print(f"Published map packs ({changed} files uploaded)")


if __name__ == "__main__":
    main()
