#!/usr/bin/env python3
"""Writes tool/licenses/RUST-NOTICES.txt: the licence texts of the Rust crates
(and the C libraries they vendor) linked into the app's native library, for
the app's licence page.

Crates whose package ships no licence file take it from tool/licenses/upstream.

Only crates compiled into the shipped library count: normal dependencies of
darklib (with darkvid) on the app's Android and iOS targets, without
proc-macros and build-only crates. A crate that may be taken under Unlicense,
0BSD or CC0 needs no notice and is skipped; otherwise the MIT, BSD, Zlib or
Apache text is copied from the crate's own files (Apache's NOTICE too).

Run from the repository root after a dependency change:
    python3 tool/licenses/rust_notices.py
It fails, writing nothing, when a crate's licence file cannot be found.
"""

import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CRATE = os.path.join(ROOT, "native", "darklib")
OUT = os.path.join(ROOT, "tool", "licenses", "RUST-NOTICES.txt")
TARGETS = [
    "aarch64-linux-android",
    "armv7-linux-androideabi",
    "x86_64-linux-android",
    "aarch64-apple-ios",
    "aarch64-apple-ios-sim",
]
OWN = {"darklib", "darkvid"}
NO_NOTICE = {"Unlicense", "0BSD", "CC0-1.0"}
# Preferred choice when a crate offers several licences.
PREFERENCE = ["MIT", "BSD-3-Clause", "BSD-2-Clause", "Zlib", "Apache-2.0"]
FILES = {
    "MIT": ["LICENSE-MIT", "LICENSE-MIT.md", "LICENSE-MIT.txt", "LICENSE.md", "LICENSE", "LICENSE.txt", "COPYING"],
    "BSD-3-Clause": ["LICENSE-BSD", "LICENSE-BSD-3-Clause", "LICENSE", "LICENSE.md", "LICENSE.txt", "COPYING"],
    "BSD-2-Clause": ["LICENSE-BSD", "LICENSE-BSD-2-Clause", "LICENSE", "LICENSE.md", "LICENSE.txt", "COPYING"],
    "Zlib": ["LICENSE-ZLIB", "LICENSE-ZLIB.md", "LICENSE-Zlib", "LICENSE", "LICENSE.md", "COPYING"],
    "Apache-2.0": ["LICENSE-APACHE", "LICENSE-APACHE.md", "LICENSE-APACHE.txt", "LICENSE-APACHE-2.0", "LICENSE", "LICENSE.md", "LICENSE.txt"],
}
# C code vendored by a -sys crate, whose licence is not the crate's.
VENDORED = {"libwebp-sys": ["vendor/COPYING"], "dart-sys": ["dart-sdk/LICENSE"]}
# Crates whose package has no licence file: the text from their repository
# (dart-sys: LICENSE-MIT.md, flutter_rust_bridge: LICENSE), or the declared
# MIT with the crate's authors (libwebp-sys has none in its repository).
UPSTREAM = os.path.join(ROOT, "tool", "licenses", "upstream")


def run(*args):
    return subprocess.run(args, cwd=CRATE, check=True, capture_output=True, text=True).stdout


def shipped():
    crates = set()
    for target in TARGETS:
        out = run("cargo", "tree", "--locked", "-e", "normal,no-proc-macro", "--target", target,
                  "--prefix", "none", "-f", "{p}")
        for line in out.splitlines():
            m = re.match(r"(\S+) v(\S+)", line)
            if m and m.group(1) not in OWN:
                crates.add((m.group(1), m.group(2)))
    return crates


def options(expr):
    """The licences a crate may be taken under: alternatives of AND-groups."""
    expr = (expr or "").replace("/", " OR ")
    return [[t.strip("() ") for t in alt.split(" AND ")] for alt in expr.split(" OR ") if alt.strip()]


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read().strip()


def main():
    meta = json.loads(run("cargo", "metadata", "--locked", "--format-version", "1"))
    packages = {(p["name"], p["version"]): p for p in meta["packages"]}
    entries, missing = [], []
    for name, version in sorted(shipped()):
        p = packages[(name, version)]
        root = os.path.dirname(p["manifest_path"])
        alts = options(p.get("license"))
        if any(len(a) == 1 and a[0] in NO_NOTICE for a in alts):
            continue
        texts = []
        upstream = os.path.join(UPSTREAM, name + ".txt")
        if os.path.isfile(upstream):
            texts.append(read(upstream))
        elif p.get("license_file"):
            texts.append(read(os.path.join(root, p["license_file"])))
        elif not alts:
            missing.append(f"{name} {version}: no licence field")
            continue
        else:
            # The alternative made of the most preferred licences.
            alt = min(alts, key=lambda a: max(PREFERENCE.index(t) if t in PREFERENCE else 99 for t in a))
            if len(alt) > 1:
                # An AND of licences (IJG AND Zlib AND BSD-3): the crate's single file holds them.
                files = [f for f in ("LICENSE", "LICENSE.md", "COPYING") if os.path.isfile(os.path.join(root, f))]
                if files:
                    texts.append(read(os.path.join(root, files[0])))
            else:
                for f in FILES.get(alt[0], []):
                    if os.path.isfile(os.path.join(root, f)):
                        texts.append(read(os.path.join(root, f)))
                        break
                if alt[0] == "Apache-2.0" and os.path.isfile(os.path.join(root, "NOTICE")):
                    texts.append(read(os.path.join(root, "NOTICE")))
            if not texts:
                missing.append(f"{name} {version}: {p.get('license')} in {root}")
                continue
        for f in VENDORED.get(name, []):
            texts.append(read(os.path.join(root, f)))
        entries.append(f"@@@ {name}\n" + "\n\n".join(texts))
    if missing:
        sys.exit("no licence file for:\n  " + "\n  ".join(missing))
    with open(OUT, "w", encoding="utf-8") as f:
        f.write("\n".join(entries) + "\n")
    print(f"{len(entries)} crates -> {os.path.relpath(OUT, ROOT)}")


if __name__ == "__main__":
    main()
