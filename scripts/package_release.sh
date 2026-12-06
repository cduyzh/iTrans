#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 - "$PROJECT_DIR" "$@" <<'PY'
"""Package an already-built, verified Universal 2 app without overwriting assets."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile


# These are the existing public site files, including the two update documents.
# Additions require an explicit review rather than publishing arbitrary local files.
WEBSITE_ALLOWLIST = {
    "index.html", "zh.html", "robots.txt", "sitemap.xml",
    "version_manifest.json", "ReleaseHistory.json",
    "download/index.html", "zh/download/index.html",
    "docs/agent-api/index.html", "zh/docs/agent-api/index.html",
    "features/ai-api-key/index.html", "zh/features/ai-api-key/index.html",
    "features/selection-translation/index.html", "zh/features/selection-translation/index.html",
    "features/terminology/index.html", "zh/features/terminology/index.html",
    "assets/app-icon.png", "assets/og-en.png", "assets/og-zh.png",
    "assets/compare-google-wtf.jpg", "assets/compare-deepseek-wtf.jpg",
    "assets/transbar-settings-ui.png",
}
EXPECTED_BUNDLE_ID = "com.cduyzh.translator"
EXPECTED_EXECUTABLE = "cduyzhTranslator"


def fail(message):
    raise RuntimeError(message)


def run(arguments, capture=False):
    return subprocess.run(arguments, check=True, text=True, capture_output=capture)


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def read_plist(path):
    with path.open("rb") as stream:
        return plistlib.load(stream)


def validate_app(app, expected, scanner):
    if app.is_symlink() or not app.is_dir() or app.suffix != ".app":
        fail(f"无效的应用包：{app}")
    info = read_plist(app / "Contents/Info.plist")
    for key in ("CFBundleIdentifier", "CFBundleExecutable", "CFBundleShortVersionString", "CFBundleVersion"):
        if str(info.get(key, "")) != str(expected.get(key, "")):
            fail(f"应用包与 Resources/Info.plist 不一致：{key}")
    for name in ("version_manifest.json", "ReleaseHistory.json"):
        if (app / "Contents/Resources" / name).read_bytes() != (scanner.parent.parent / "Resources" / name).read_bytes():
            fail(f"应用包内 {name} 与 Resources 不一致，请重新构建")
    executable = app / "Contents/MacOS" / EXPECTED_EXECUTABLE
    architectures = run(["/usr/bin/lipo", "-archs", str(executable)], capture=True).stdout.split()
    if not {"arm64", "x86_64"}.issubset(architectures):
        fail("发布包必须同时包含 arm64 和 x86_64；请先执行 ./build_app.sh --universal")
    run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)])
    run([sys.executable, str(scanner), "--bundle", str(app)])
    return sorted(architectures)


def package_website(project, stage, output):
    source = project / "website"
    if source.is_symlink() or not source.is_dir():
        fail("website 必须是本地真实目录，不能是符号链接")
    for name in ("version_manifest.json", "ReleaseHistory.json"):
        candidate = source / name
        if candidate.is_symlink() or not candidate.is_file():
            fail(f"官网缺少真实更新文档：{name}")
        if candidate.read_bytes() != (project / "Resources" / name).read_bytes():
            fail(f"website/{name} 与 Resources/{name} 不一致，请先同步")

    selected = {}
    excluded = 0
    for path in sorted(source.rglob("*")):
        relative = path.relative_to(source)
        if path.is_symlink() or any(part.startswith(".") for part in relative.parts):
            excluded += 1
            continue
        if not path.is_file():
            continue
        name = relative.as_posix()
        if name not in WEBSITE_ALLOWLIST:
            fail(f"官网存在未审核的发布文件，请先检查并更新白名单：{name}")
        selected[name] = path
    missing = WEBSITE_ALLOWLIST.difference(selected)
    if missing:
        fail("官网缺少白名单文件：" + ", ".join(sorted(missing)))

    public = stage / "public-site"
    public.mkdir()
    for name, source_file in selected.items():
        target = public / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source_file, target)
    run([sys.executable, str(project / "scripts/scan_release_secrets.py"), str(public)])

    with zipfile.ZipFile(output, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name in sorted(selected):
            archive.write(public / name, arcname=name)
    with zipfile.ZipFile(output) as archive:
        if set(archive.namelist()) != WEBSITE_ALLOWLIST or len(archive.namelist()) != len(WEBSITE_ALLOWLIST):
            fail("官网 ZIP 的文件列表校验失败")
        if archive.testzip() is not None:
            fail("官网 ZIP 完整性校验失败")
        for item in archive.infolist():
            if item.filename.startswith("/") or ".." in Path(item.filename).parts:
                fail("官网 ZIP 包含不安全路径")
            if (item.external_attr >> 16) & 0o170000 == 0o120000:
                fail("官网 ZIP 包含符号链接")
        for name in ("version_manifest.json", "ReleaseHistory.json"):
            if archive.read(name) != (project / "Resources" / name).read_bytes():
                fail(f"官网 ZIP 中的 {name} 与 Resources 不一致")
    print(f"官网白名单校验：{len(selected)} 个文件；排除 {excluded} 个隐藏项或符号链接。", flush=True)


def main():
    project = Path(sys.argv[1]).resolve()
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", nargs="?", default=str(project / ".build.noindex/iTrans.app"), help="已构建的 Universal 2 iTrans.app")
    parser.add_argument("--website", action="store_true", help="另打包已审核的公开官网文件")
    parser.add_argument("--output-dir", type=Path, default=project / "dist", help="输出目录，已存在的同名资产会报错")
    args = parser.parse_args(sys.argv[2:])
    if sys.platform != "darwin":
        fail("DMG 发布打包仅支持 macOS")
    expected = read_plist(project / "Resources/Info.plist")
    if expected.get("CFBundleIdentifier") != EXPECTED_BUNDLE_ID or expected.get("CFBundleExecutable") != EXPECTED_EXECUTABLE:
        fail("Resources/Info.plist 的应用标识或可执行文件名不符合 iTrans 发布约定")
    version = str(expected.get("CFBundleShortVersionString", ""))
    build = str(expected.get("CFBundleVersion", ""))
    if re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) is None or re.fullmatch(r"[1-9][0-9]*", build) is None:
        fail("发布版本必须是正式 SemVer，构建号必须为正整数")
    source = Path(args.app).expanduser().absolute()
    scanner = project / "scripts/scan_release_secrets.py"
    architectures = validate_app(source, expected, scanner)

    destination = args.output_dir.expanduser().absolute()
    if destination.is_symlink():
        fail("输出目录不能是符号链接")
    destination.mkdir(parents=True, exist_ok=True)
    names = [f"iTrans-{version}.dmg"]
    if args.website:
        names.append("iTrans-website.zip")
    for name in names + ["SHA256SUMS"]:
        target = destination / name
        if target.exists() or target.is_symlink():
            fail(f"目标已存在，未覆盖任何资产：{target}。可通过 --output-dir 指定新目录。")

    # Keep staging private and on the destination filesystem so final hard links are
    # exclusive, atomic, and never overwrite a concurrently created file.
    with tempfile.TemporaryDirectory(prefix=".itrans-release-", dir=destination) as temporary:
        stage = Path(temporary)
        root = stage / "dmg-root"
        root.mkdir()
        bundled = root / "iTrans.app"
        run(["/usr/bin/ditto", "--norsrc", "--noextattr", "--noqtn", str(source), str(bundled)])
        validate_app(bundled, expected, scanner)
        (root / "Applications").symlink_to("/Applications", target_is_directory=True)
        dmg = stage / names[0]
        run(["/usr/bin/hdiutil", "create", "-volname", f"iTrans {version}", "-srcfolder", str(root), "-format", "UDZO", "-imagekey", "zlib-level=9", str(dmg)])
        run(["/usr/bin/hdiutil", "verify", str(dmg)])
        if args.website:
            package_website(project, stage, stage / "iTrans-website.zip")

        assets = [{"name": name, "path": str(destination / name), "bytes": (stage / name).stat().st_size, "sha256": digest(stage / name)} for name in names]
        checksums = stage / "SHA256SUMS"
        checksums.write_text("".join(f"{asset['sha256']}  {asset['name']}\n" for asset in assets), encoding="utf-8")
        for name in names + ["SHA256SUMS"]:
            os.link(stage / name, destination / name)
        summary = {"version": version, "build": int(build), "architectures": architectures, "assets": assets, "checksums": str(destination / "SHA256SUMS")}
        print("ITRANS_RELEASE_ASSETS " + json.dumps(summary, ensure_ascii=False, sort_keys=True), flush=True)
    return 0


try:
    raise SystemExit(main())
except (OSError, ValueError, RuntimeError, plistlib.InvalidFileException, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
    print(f"发布打包失败：{error}", file=sys.stderr)
    raise SystemExit(1)
PY
