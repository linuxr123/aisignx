"""Write components.json, ffmpeg-source.json, THIRD-PARTY-NOTICES.txt and SHA256SUMS for a Windows server bundle.

Run by Build-ServerBundle.ps1 with the bundle's own Python, in isolated mode:
    python\\python.exe -I tools\\windows-build\\bundle_meta.py --root <bundle> --info <info.json>

info.json (written by the build script) holds the AiSignX version, the git commit and whether the tree was
dirty, the paths of sources.json and of the pip report (pip install --report: the wheel and its SHA-256 for
every package), and the pip used. Only the standard library is used. SHA256SUMS is written last and lists
every other file in the bundle.

ffmpeg is not in the bundle. ffmpeg-source.json carries its pin (URL, size, SHA-256, which files to unpack)
for the setup program, which downloads it from its publisher at install time into tools\\ffmpeg.

    python\\python.exe -I tools\\windows-build\\bundle_meta.py --verify <bundle>
checks SHA256SUMS instead: every listed file must match and no file may be missing or unlisted. The files
the setup program adds (INSTALL_TIME: tools\\ and aisignx-env-file.txt) are not part of the bundle: the build
refuses to run when they exist, and the check skips them.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from datetime import datetime, timezone
from importlib import metadata
from pathlib import Path

LICENSE_NAME = re.compile(r"^(LICEN[CS]E|COPYING|NOTICE|AUTHORS)", re.I)
SUMS = "SHA256SUMS"
FFMPEG_SOURCE = "ffmpeg-source.json"
# Added by the setup program after the build, so never listed in SHA256SUMS (and never present at build time).
INSTALL_TIME = ("tools/", "aisignx-env-file.txt")
RULE = "=" * 78


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def licence_of(dist: metadata.Distribution) -> str:
    md = dist.metadata
    expr = md.get("License-Expression")
    if expr:
        return expr.strip()
    text = (md.get("License") or "").strip()
    if text and "\n" not in text and len(text) < 80:
        return text
    found = [c.split("::")[-1].strip() for c in md.get_all("Classifier") or [] if c.startswith("License ::")]
    return ", ".join(found) or (text.splitlines()[0][:80] if text else "see licence text")


def licence_files(dist: metadata.Distribution) -> list[Path]:
    out = []
    for f in dist.files or []:
        parts = f.parts
        if len(parts) >= 2 and parts[0].endswith(".dist-info") and (parts[1] == "licenses" or LICENSE_NAME.match(parts[-1])):
            out.append(Path(dist.locate_file(f)))
    return sorted(set(out), key=lambda p: str(p).lower())


def packages(site: Path, report: dict) -> list[dict]:
    wheels = {}
    for item in report.get("install", []):
        name = metadata_name(item["metadata"]["name"])
        info = item.get("download_info", {})
        hashes = info.get("archive_info", {}).get("hashes", {})
        wheels[name] = {"wheel": info.get("url", "").rsplit("/", 1)[-1], "sha256": hashes.get("sha256", "")}
    result = []
    for dist in sorted(metadata.distributions(path=[str(site)]), key=lambda d: metadata_name(d.metadata["Name"])):
        name = metadata_name(dist.metadata["Name"])
        if name not in wheels or not wheels[name]["sha256"]:
            raise SystemExit(f"{name} is in site-packages but not in the pip report with a SHA-256")
        result.append({"name": dist.metadata["Name"], "version": dist.version, "license": licence_of(dist),
                       **wheels.pop(name), "_dist": dist})
    if wheels:
        raise SystemExit(f"in the pip report but not installed: {', '.join(sorted(wheels))}")
    return result


def metadata_name(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n").rstrip() + "\n"


def write_notices(root: Path, info: dict, pkgs: list[dict]) -> None:
    src = info["sources"]
    py, ws, ff = src["python"], src["winsw"], src["ffmpeg"]
    commit = info["commit"][:12] + (" (dev build: uncommitted changes)" if info["dirty"] else "")
    parts = [
        f"AiSignX Server {info['version']}: third-party components\n",
        "AiSignX itself is licensed under the GNU Affero General Public License v3.0 (AGPL-3.0);\n"
        f"its source is at https://github.com/linuxr123/aisignx (this bundle: commit {commit}).\n",
        "This bundle contains the programs below. Each keeps its own licence; the full texts follow.\n",
        f"  Python {py['version']} (embeddable)".ljust(46) + "python\\               PSF-2.0 (and the others in its LICENSE.txt)",
        f"  WinSW {ws['version']}".ljust(46) + f"winsw\\                {ws['license']}",
    ]
    for p in pkgs:
        parts.append(f"  {p['name']} {p['version']}".ljust(46) + f"python\\site-packages  {p['license']}")
    parts += [
        "",
        RULE,
        "FFmpeg (not included)",
        RULE,
        "FFmpeg is not part of this bundle. The AiSignX setup program downloads it at install time from its",
        f"publisher, gyan.dev ({ff['build']} build of FFmpeg {ff['version']}):",
        f"  {ff['url']}",
        f"  SHA-256 {ff['sha256']}, {ff['size']} bytes (see {FFMPEG_SOURCE}),",
        "and unpacks ffmpeg.exe and ffprobe.exe with the build's LICENSE and README.txt into tools\\ffmpeg.",
        f"FFmpeg comes to you from gyan.dev under its own licence ({ff['license']}, see tools\\ffmpeg\\LICENSE",
        f"after the download); its source is at {ff['source_url']} and the build scripts at",
        f"{ff['build_scripts_url']}. AiSignX runs ffmpeg.exe and ffprobe.exe as separate programs.",
        "",
    ]

    def section(title: str, files: list[Path]) -> None:
        parts.extend([RULE, title, RULE])
        for f in files:
            parts.append(f"--- {f.relative_to(root).as_posix()} ---")
            parts.append(read_text(f))

    section(f"Python {py['version']}", [root / "python" / "LICENSE.txt"])
    section(f"WinSW {ws['version']}", [root / "winsw" / "LICENSE.txt"])
    for p in pkgs:
        files = licence_files(p["_dist"])
        if not files:
            parts.extend([RULE, f"{p['name']} {p['version']}", RULE, f"Licence: {p['license']} (no licence file in the wheel)\n"])
        else:
            section(f"{p['name']} {p['version']} ({p['license']})", files)
    (root / "THIRD-PARTY-NOTICES.txt").write_text("\n".join(parts), encoding="utf-8", newline="\r\n")


def write_components(root: Path, info: dict, pkgs: list[dict]) -> None:
    src = info["sources"]
    keep = lambda d, keys: {k: d[k] for k in keys if k in d}  # noqa: E731
    data = {
        "aisignx": info["version"],
        "built_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "git_commit": info["commit"],
        "dirty": bool(info["dirty"]),
        "dev_build": bool(info["dirty"]),
        "python": keep(src["python"], ("version", "url", "sha256", "authenticode_subject")),
        "winsw": keep(src["winsw"], ("version", "url", "sha256", "license")),
        "ffmpeg": {**keep(src["ffmpeg"], ("version", "build", "url", "sha256", "size", "license")), "bundled": False,
                   "pin": FFMPEG_SOURCE},
        "pip": info["pip"],
        "packages": [{k: v for k, v in p.items() if not k.startswith("_")} for p in pkgs],
    }
    (root / "components.json").write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def write_ffmpeg_source(root: Path, info: dict) -> None:
    """The ffmpeg pin for the setup program: download url, check size and sha256, unpack extract into install_dir."""
    ff = info["sources"]["ffmpeg"]
    if not re.fullmatch(r"[0-9a-f]{64}", ff["sha256"]) or not ff["url"].startswith("https://") or int(ff["size"]) <= 0:
        raise SystemExit("bad ffmpeg pin in sources.json")
    data = {
        "_comment": "Not bundled: the setup program downloads this file from its publisher at install time, refuses "
                    "it unless size and sha256 match, and unpacks the 'extract' members (paths below the zip's "
                    "single top folder) into install_dir, relative to the bundle folder.",
        "name": "FFmpeg", "version": ff["version"], "build": ff["build"], "license": ff["license"],
        "url": ff["url"], "file": ff["file"], "size": int(ff["size"]), "sha256": ff["sha256"],
        "extract": ff["extract"], "install_dir": ff["install_dir"],
        "homepage": ff.get("homepage", ""), "source_url": ff.get("source_url", ""),
    }
    (root / FFMPEG_SOURCE).write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def _install_time(rel: str) -> bool:
    return any(rel == p or (p.endswith("/") and rel.startswith(p)) for p in INSTALL_TIME)


def listed_files(root: Path) -> list[Path]:
    rels = ((p, p.relative_to(root).as_posix()) for p in root.rglob("*") if p.is_file())
    return [p for p, rel in sorted(rels, key=lambda x: x[1]) if rel != SUMS and not _install_time(rel)]


def write_sums(root: Path) -> None:
    lines = [f"{sha256(p)}  {p.relative_to(root).as_posix()}\n" for p in listed_files(root)]
    (root / SUMS).write_text("".join(lines), encoding="utf-8", newline="\n")


def verify_sums(root: Path) -> int:
    want = {}
    for line in (root / SUMS).read_text(encoding="utf-8").splitlines():
        m = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
        if not m:
            print(f"bad line in {SUMS}: {line!r}", file=sys.stderr)
            return 1
        want[m.group(2)] = m.group(1)
    have = {p.relative_to(root).as_posix(): p for p in listed_files(root)}
    bad = [f"missing: {n}" for n in sorted(set(want) - set(have))]
    bad += [f"not listed: {n}" for n in sorted(set(have) - set(want))]
    bad += [f"changed: {n}" for n in sorted(set(want) & set(have)) if sha256(have[n]) != want[n]]
    for b in bad:
        print(b, file=sys.stderr)
    print(f"{SUMS}: {len(want)} files, {'OK' if not bad else f'{len(bad)} problems'}")
    return 1 if bad else 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", type=Path)
    ap.add_argument("--info", type=Path)
    ap.add_argument("--verify", type=Path, metavar="BUNDLE")
    args = ap.parse_args(argv)
    if args.verify:
        return verify_sums(args.verify.resolve())
    root = args.root.resolve()
    early = [p.name for p in root.iterdir() if _install_time(p.name + ("/" if p.is_dir() else ""))]
    if early:
        raise SystemExit(f"files that only the setup program may add are in the bundle: {early}")
    info = json.loads(args.info.read_text(encoding="utf-8-sig"))
    info["sources"] = json.loads(Path(info["sources_file"]).read_text(encoding="utf-8-sig"))
    report = json.loads(Path(info["pip_report_file"]).read_text(encoding="utf-8"))
    pkgs = packages(root / "python" / "site-packages", report)
    write_components(root, info, pkgs)
    write_ffmpeg_source(root, info)
    write_notices(root, info, pkgs)
    write_sums(root)
    print(f"components.json, {FFMPEG_SOURCE}, THIRD-PARTY-NOTICES.txt, {SUMS}: {len(pkgs)} packages")
    return 0


if __name__ == "__main__":
    sys.exit(main())
