"""Package a Release build of the isolated Saber Drive Dev runner on Windows.

Uses only the Python standard library and Inno Setup. The input DLLs are
checked in place. No download, elevation or change to the release tree.
"""

import argparse
from hashlib import sha256
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import struct
import subprocess
import tarfile
from zipfile import ZIP_DEFLATED, ZipFile

REPO = Path(__file__).resolve().parent.parent
PRODUCT = "Saber-Drive-Dev-Windows"
PDFIUM_TGZ = "9a964261760cff52570aabf038ab346d3a5034dd8b30d0d5fe8861235d356b8b"
PDFIUM_DLL = "4b0dec92555d69437bef0df37be630181ab3e83a6823ca264ede355a4f2ef994"
SQLITE_DLL = "563a01a5fbb929844df1a9f6a84f73f7a53b9b183ebda8cb8399d69567adff09"
RUNTIME = ("msvcp140.dll", "vcruntime140.dll", "vcruntime140_1.dll")
NATIVE = """
SaberDriveDev.exe connectivity_plus_plugin.dll dynamic_color_plugin.dll
file_selector_windows_plugin.dll flutter_secure_storage_windows_plugin.dll
flutter_windows.dll irondash_engine_context_plugin.dll pdfium.dll
pdfrx_pdfium_gate.dll printing_plugin.dll screen_retriever_windows_plugin.dll
sentry.dll share_plus_plugin.dll sqlite3.dll super_native_extensions_native.dll
super_native_extensions_plugin.dll url_launcher_windows_plugin.dll
window_manager_plugin.dll window_to_front_plugin.dll
""".split()


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def digest(path):
    with path.open("rb") as data:
        result = sha256()
        for chunk in iter(lambda: data.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def x64(path):
    with path.open("rb") as data:
        require(data.read(2) == b"MZ", path.name)
        data.seek(60)
        data.seek(struct.unpack("<I", data.read(4))[0])
        require(data.read(6) == b"PE\x00\x00\x64\x86", f"Expected x64 binary: {path.name}")


def verify_identity(binary, runtime):
    # Query only the supplied runner and the three app-local CRT files.
    ps = Path(os.environ["ProgramFiles"]) / "PowerShell/7/pwsh.exe"
    if not ps.is_file():
        ps = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
    command = r"""
    $ErrorActionPreference = 'Stop'
    Import-Module (Join-Path $PSHOME 'Modules/Microsoft.PowerShell.Security')
    $v = (Get-Item -LiteralPath $env:SABER_WIN_RUNNER).VersionInfo
    if ($v.CompanyName -ne 'SaberDriveDev' -or $v.ProductName -ne 'Saber Drive Dev' -or
        $v.OriginalFilename -ne 'SaberDriveDev.exe') { throw 'Unexpected product identity' }
    foreach ($name in 'msvcp140.dll','vcruntime140.dll','vcruntime140_1.dll') {
      $cert = Get-AuthenticodeSignature -LiteralPath (Join-Path $env:SABER_WIN_RUNTIME $name)
      if ($cert.Status -ne 'Valid' -or $cert.SignerCertificate.Subject -notlike '*Microsoft Corporation*') {
        throw 'Unverified Microsoft runtime'
      }
    }
    Write-Output $v.ProductVersion
    """
    return subprocess.check_output(
        [ps, "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", command],
        env={**os.environ, "SABER_WIN_RUNNER": str(binary), "SABER_WIN_RUNTIME": str(runtime)},
        creationflags=subprocess.CREATE_NO_WINDOW, text=True,
    ).strip()


def copy(source, base, dest):
    require(source.is_file() and source.resolve().is_relative_to(base), source.name)
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, dest)
    require(digest(dest) == digest(source), f"Copy failed: {dest.name}")


def include_notices(bundle, pdfium):
    copy(REPO / "LICENSE.md", REPO, bundle / "LICENSE.md")
    with tarfile.open(pdfium, "r:gz") as tgz:
        for item in tgz:
            if not item.isfile() or not (item.name == "LICENSE" or item.name.startswith("licenses/")):
                continue
            path = PurePosixPath(item.name)
            require(not path.is_absolute() and ".." not in path.parts, item.name)
            target = bundle / "third_party/pdfium" / path
            target.parent.mkdir(parents=True, exist_ok=True)
            with tgz.extractfile(item) as src, target.open("xb") as output:
                shutil.copyfileobj(src, output)
    require((bundle / "third_party/pdfium/licenses/pdfium.txt").is_file(), "PDFium license")
    guide = (REPO / "docs/windows-guide.md").read_text(encoding="utf-8")
    (bundle / "使用说明.txt").write_text(guide, encoding="utf-8-sig")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("release", "crt", "iscc", "chinese", "pdfium", "out"):
        parser.add_argument("--" + name, required=True, type=lambda s: Path(s).resolve())
    args = parser.parse_args()
    require(os.name == "nt", "Requires Windows")
    require(digest(args.pdfium) == PDFIUM_TGZ, "Expected PDFium chromium/8125 x64 archive")
    require(digest(args.release / "pdfium.dll") == PDFIUM_DLL, "Unexpected PDFium DLL")
    require(digest(args.release / "sqlite3.dll") == SQLITE_DLL, "Unexpected SQLite DLL")
    require(args.chinese.is_file() and args.iscc.is_file(), "Missing Inno Setup compiler or messages")
    require(not args.out.is_relative_to(args.release), "Output must be outside Release")
    version = verify_identity(args.release / "SaberDriveDev.exe", args.crt)
    folder = args.out / (PRODUCT + "-x64")
    archive = folder.with_suffix(".zip")
    setup = args.out / (PRODUCT + "-Setup.exe")
    checks = args.out / "Saber-Windows-SHA256.txt"
    require(not any(p.exists() for p in (folder, archive, setup, checks)), "Use a new output folder")
    folder.mkdir(parents=True)
    for name in NATIVE + list(RUNTIME):
        base = args.crt if name in RUNTIME else args.release
        x64(base / name)
        copy(base / name, base, folder / name)
    for name in ("data/app.so", "data/icudtl.dat"):
        copy(args.release / name, args.release, folder / name)
    assets = args.release / "data/flutter_assets"
    for item in assets.rglob("*"):
        if not item.is_file():
            continue
        relative = item.relative_to(assets)
        known = str(relative) in ("NOTICES.Z", "FontManifest.json", "NativeAssetsManifest.json", "AssetManifest.bin")
        require(known or item.suffix.lower() in (".frag", ".png", ".ttf", ".otf", ".svg")
                or item.name == "OFL.txt", f"Review new asset before packaging: {relative}")
        copy(item, args.release, folder / item.relative_to(args.release))
    release_assets = folder / "data/flutter_assets"
    for name in ("NOTICES.Z", "AssetManifest.bin", "FontManifest.json"):
        require((release_assets / name).is_file(), name)
    manifest = json.loads((release_assets / "NativeAssetsManifest.json").read_bytes())
    for kind, name in manifest["native-assets"]["windows_x64"].values():
        require(kind == "absolute" and name in NATIVE and (folder / name).is_file(), name)
    include_notices(folder, args.pdfium)
    (folder / "VERSION.txt").write_text(f"Saber Drive Dev {version} Windows x64\n", encoding="ascii")
    files = sorted(p for p in folder.rglob("*") if p.is_file())
    checksums = folder / "SHA256.txt"
    checksums.write_text("".join(
        f"{digest(p)}  {p.relative_to(folder).as_posix()}\n" for p in files
    ), encoding="utf-8")
    with ZipFile(archive, "x", compression=ZIP_DEFLATED, compresslevel=7) as output:
        for item in [*files, checksums]:
            output.write(item, item.relative_to(args.out).as_posix())
    with ZipFile(archive) as z:
        require(z.testzip() is None, "Bad ZIP")
        for i in z.infolist():
            require(sha256(z.read(i)).hexdigest() == digest(args.out / i.filename), i.filename)
    subprocess.run(
        [args.iscc, "/Q", f"/DBundlePath={folder}", f"/DArtifactPath={args.out}",
         f"/DMessagesZh={args.chinese}", REPO / "installers/drive_dev_windows.iss"],
        check=True, creationflags=subprocess.CREATE_NO_WINDOW,
    )
    require(setup.is_file() and setup.stat().st_size > 1000000, "Missing installer")
    print(f"Windows {version} | {len(files)+1} files")
    with checks.open("x", encoding="ascii", newline="\n") as sums:
        for artifact in (setup, archive):
            value = digest(artifact)
            sums.write(f"{value}  {artifact.name}\n")
            print(value, artifact.name, artifact.stat().st_size)


if __name__ == "__main__":
    main()
