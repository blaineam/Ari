#!/usr/bin/env python3
"""Third-party notices for every Swift package pinned in Package.resolved.

    python3 scripts/third-party-notices.py            # rewrite THIRD-PARTY-NOTICES.md (needs `gh`, reads GitHub)
    python3 scripts/third-party-notices.py --check    # offline: fail when a pin has no entry (CI)

Licence texts are read from each package at its pinned revision. The table of parts that are not
Swift packages, above the marker, is written by hand and kept as it is.
"""
import base64
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
NOTICES = os.path.join(ROOT, "THIRD-PARTY-NOTICES.md")
# The app's own lock file first: where both name a package, its revision is the one that ships.
RESOLVED = ["Ari.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", "Package.resolved"]
MARKER = "<!-- Everything below is written by scripts/third-party-notices.py -->"
NAMED = re.compile(r"^(licen[cs]e|copying|notice)", re.I)
# Source that a package carries inside itself, with its own licence.
CARRIED = {"mlx-swift": ["Source/Cmlx/" + d for d in ("mlx", "mlx-c", "fmt", "json", "metal-cpp")]}
# Parts that are not Swift packages but need their text here.
OTHERS = [("llama.cpp and ggml", "ggml-org/llama.cpp"), ("marked", "markedjs/marked"), ("Prism", "PrismJS/prism")]


def pins():
    found = {}
    for name in RESOLVED:
        with open(os.path.join(ROOT, name), encoding="utf-8") as f:
            for pin in json.load(f)["pins"]:
                url = re.sub(r"\.git$", "", pin["location"])
                found.setdefault(pin["identity"], (url, pin["state"]["revision"]))
    return dict(sorted(found.items()))


def entry(identity, url):
    return f"| {identity} | {url} |"


def check():
    with open(NOTICES, encoding="utf-8") as f:
        text = f.read()
    missing = [i for i, (url, _) in pins().items()
               if entry(i, url) not in text or f"\n### {i}\n" not in text]
    if missing:
        sys.exit("THIRD-PARTY-NOTICES.md has no entry for: " + ", ".join(missing)
                 + "\nRun python3 scripts/third-party-notices.py and commit.")
    print(f"{len(pins())} pinned packages all have a notices entry")


def api(path):
    r = subprocess.run(["gh", "api", path], capture_output=True, text=True)
    return json.loads(r.stdout) if r.returncode == 0 else None


def texts(repo, ref, folder=""):
    """[(file, text)] for the licence and notice files in one folder of a repository."""
    listing = api(f"repos/{repo}/contents/{folder}?ref={ref}")
    if isinstance(listing, dict) and listing.get("type") == "submodule":
        sub = re.sub(r"^.*github\.com[:/]|\.git$", "", listing["submodule_git_url"])
        return [(f"{folder}/{name}", body) for name, body in texts(sub, listing["sha"])]
    found = []
    for item in listing or []:
        if item["type"] == "file" and NAMED.search(item["name"]):
            blob = api(f"repos/{repo}/git/blobs/{item['sha']}")
            body = base64.b64decode(blob["content"]).decode("utf-8", "replace").replace("\r\n", "\n")
            found.append(((folder + "/" if folder else "") + item["name"],
                          "\n".join(line.rstrip() for line in body.split("\n")).strip("\n")))
    return found


def section(title, files):
    if not files:
        sys.exit(f"{title}: no licence file found")
    return "".join(f"\n#### {name}\n\n~~~~text\n{body}\n~~~~\n" for name, body in files)


def write():
    with open(NOTICES, encoding="utf-8") as f:
        head = f.read().split(MARKER)[0].rstrip("\n")
    table = ["| Package | Source |", "|---|---|"]
    bodies = []
    for identity, (url, revision) in pins().items():
        repo = url.split("github.com/")[1]
        files = texts(repo, revision)
        for folder in CARRIED.get(identity, []):
            files += texts(repo, revision, folder)
        if not files:
            # The author added the licence file after this revision: take the one GitHub shows now, and say so.
            now = api(f"repos/{repo}/license")
            if now:
                body = base64.b64decode(now["content"]).decode("utf-8", "replace").replace("\r\n", "\n")
                files = [(now["path"] + " (published after the pinned revision)", body.strip("\n"))]
        table.append(entry(identity, url))
        bodies.append(f"\n### {identity}\n" + section(identity, files))
        print(identity, [n for n, _ in files])
    for title, repo in OTHERS:
        bodies.append(f"\n### {title}\n" + section(title, texts(repo, "HEAD")))
    with open(NOTICES, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join([head, "", MARKER, "", "## Swift packages", ""] + table + ["", "## License texts"]) + "\n" + "".join(bodies))


if __name__ == "__main__":
    check() if "--check" in sys.argv[1:] else write()
