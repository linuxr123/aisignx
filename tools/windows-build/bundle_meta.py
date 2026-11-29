"""Write components.json, THIRD-PARTY-NOTICES.txt and SHA256SUMS for a Windows server bundle.

Run by Build-ServerBundle.ps1 with the bundle's own Python, in isolated mode:
    python\\python.exe -I tools\\windows-build\\bundle_meta.py --root <bundle> --info <info.json>

info.json (written by the build script) holds the AiSignX version, the paths of sources.json and of
the pip report (pip install --report: the wheel and its SHA-256 for every package), and the pip used.
Only the standard library is used. SHA256SUMS is written last and lists every other file in the bundle.

    python\\python.exe -I tools\\windows-build\\bundle_meta.py --verify <bundle>
checks SHA256SUMS instead: every listed file must match and no file may be missing or unlisted.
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
    parts = [
        f"AiSignX Server {info['version']}: third-party components\n",
        "AiSignX itself is licensed under the GNU Affero General Public License v3.0 (AGPL-3.0);\n"
        "its source is at https://github.com/linuxr123/aisignx.\n",
        "This bundle contains the programs below. Each keeps its own licence; the full texts follow.\n",
        f"  Python {py['version']} (embeddable)".ljust(46) + "python\\               PSF-2.0 (and the others in its LICENSE.txt)",
        f"  WinSW {ws['version']}".ljust(46) + f"winsw\\                {ws['license']}",
        f"  FFmpeg {ff['version']} ({ff['build']})".ljust(46) + f"ffmpeg\\               {ff['license']}",
    ]
    for p in pkgs:
        parts.append(f"  {p['name']} {p['version']}".ljust(46) + f"python\\site-packages  {p['license']}")
    parts += [
        "",
        RULE,
        "FFmpeg: corresponding source (GNU GPL)",
        RULE,
        f"ffmpeg.exe and ffprobe.exe are the {ff['build']} build of FFmpeg {ff['version']},",
        f"downloaded from {ff['url']}",
        f"(SHA-256 {ff['sha256']}).",
        "They are licensed under the GNU General Public License version 3 or later (ffmpeg\\LICENSE).",
        "The FFmpeg source code for this version is at",
        f"  {ff['source_url']}",
        f"  SHA-256 {ff['source_sha256']}",
        f"and the build scripts and the list of the libraries built in are at {ff['build_scripts_url']}",
        "(see also ffmpeg\\README.txt). On request, the distributor of this bundle provides a copy of",
        "that source for at least three years from the date of distribution.",
        "",
    ]

    def section(title: str, files: list[Path]) -> None:
        parts.extend([RULE, title, RULE])
        for f in files:
            parts.append(f"--- {f.relative_to(root).as_posix()} ---")
            parts.append(read_text(f))

    section(f"Python {py['version']}", [root / "python" / "LICENSE.txt"])
    section(f"WinSW {ws['version']}", [root / "winsw" / "LICENSE.txt"])
    section(f"FFmpeg {ff['version']}", [root / "ffmpeg" / "LICENSE"])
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
        "python": keep(src["python"], ("version", "url", "sha256", "authenticode_subject")),
        "winsw": keep(src["winsw"], ("version", "url", "sha256", "license")),
        "ffmpeg": keep(src["ffmpeg"], ("version", "build", "url", "sha256", "license", "source_url", "source_sha256")),
        "pip": info["pip"],
        "packages": [{k: v for k, v in p.items() if not k.startswith("_")} for p in pkgs],
    }
    (root / "components.json").write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def listed_files(root: Path) -> list[Path]:
    return sorted((p for p in root.rglob("*") if p.is_file() and p.relative_to(root).as_posix() != SUMS),
                  key=lambda p: p.relative_to(root).as_posix())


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
    info = json.loads(args.info.read_text(encoding="utf-8-sig"))
    info["sources"] = json.loads(Path(info["sources_file"]).read_text(encoding="utf-8-sig"))
    report = json.loads(Path(info["pip_report_file"]).read_text(encoding="utf-8"))
    pkgs = packages(root / "python" / "site-packages", report)
    write_components(root, info, pkgs)
    write_notices(root, info, pkgs)
    write_sums(root)
    print(f"components.json, THIRD-PARTY-NOTICES.txt, {SUMS}: {len(pkgs)} packages")
    return 0


if __name__ == "__main__":
    sys.exit(main())
