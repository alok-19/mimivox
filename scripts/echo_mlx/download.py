"""Install the pinned Echo assets only. No Hub account or remote Python code."""

import fcntl
import hashlib
import json
import os
import shutil
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.request import Request, urlopen

REVISION = "2b4f196267a989a8160ac252e64d4da6d8c5bac0"
BASE = f"https://huggingface.co/rafazafar/Index-Echo-S2ST-2B-MLX/resolve/{REVISION}/"
FILES = json.loads(Path(__file__).with_name("weights.json").read_text())


def size(path):
    return path.stat().st_size if path.exists() else 0


def verify(path, asset):
    if size(path) != asset["bytes"]:
        return False
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest() == asset["sha256"]


def fetch(root, asset):
    dest = root / asset["path"]
    if verify(dest, asset):
        return
    dest.parent.mkdir(parents=True, exist_ok=True)
    part = dest.with_suffix(dest.suffix + ".part")
    for attempt in range(3):
        if verify(part, asset):
            break
        offset = size(part)
        if offset >= asset["bytes"]:
            offset = 0
        req = Request(BASE + asset["path"])
        if offset:
            req.add_header("Range", f"bytes={offset}-")
        try:
            with urlopen(req, timeout=60) as response:
                if response.status == 200:
                    offset = 0
                elif response.status != 206 or not response.headers.get(
                    "Content-Range", ""
                ).startswith(f"bytes {offset}-"):
                    raise OSError("Invalid range")
                with part.open("ab" if offset else "wb") as f:
                    while chunk := response.read(1024**2):
                        if f.tell() + len(chunk) > asset["bytes"]:
                            raise OSError("Unexpected download size")
                        f.write(chunk)
            if verify(part, asset):
                break
        except OSError:
            if attempt == 2:
                raise
        time.sleep(1 + attempt)
    else:
        raise OSError("Model verification failed")
    part.replace(dest)


def install(root):
    os.umask(0o077)
    root.mkdir(parents=True, exist_ok=True)
    with (root / ".install.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        missing = sum(
            max(0, a["bytes"] - size(root / (a["path"] + ".part")))
            for a in FILES
            if size(root / a["path"]) != a["bytes"]
        )
        if shutil.disk_usage(root).free < missing + 256 * 1024**2:
            raise OSError("Insufficient disk space")
        with ThreadPoolExecutor(4) as pool:
            list(pool.map(lambda a: fetch(root, a), FILES))


if __name__ == "__main__":
    install(Path(sys.argv[1]) / "weights")
