#!/usr/bin/env python3
"""Switch the macOS app icon and in-app logo together using PNG snapshots."""
import argparse
from pathlib import Path
import struct
import tempfile

ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / "Sources/CloudDrive/Assets.xcassets"
VERSIONS = ("Classic", "Crystal", "SoftGlass", "Refined-3.0", "Snow-3.1", "Ice-3.2", "Ice-3.2-Edge")
SIZES = {
    f"AppIcon.appiconset/icon_{n}x{n}{suffix}.png": n * scale
    for n in (16, 32, 128, 256, 512)
    for suffix, scale in (("", 1), ("@2x", 2))
}
SIZES.update({
    "AppIcon.appiconset/AppIcon-512@2x.png": 1024,
    "Logo.imageset/logo.png": 128,
    "Logo.imageset/logo@2x.png": 256,
})


def snapshot(folder):
    return {name: (folder / name).read_bytes() for name in SIZES}


def apply(folder, files):
    # Stage all changes before replacing any resource.
    with tempfile.TemporaryDirectory(dir=folder.parent) as tmp:
        for name, data in files.items():
            (Path(tmp) / Path(name).name).write_bytes(data)
        for name in files:
            (Path(tmp) / Path(name).name).replace(folder / name)


def main():
    parser = argparse.ArgumentParser(description="查看或切换主图标和应用内 Logo（PNG）")
    parser.add_argument("version", choices=VERSIONS, nargs="?")
    args = parser.parse_args()
    current = snapshot(ASSETS)
    versions = {}
    for version in VERSIONS:
        files = snapshot(ROOT / "Design" / version / "Assets")
        for name, size in SIZES.items():
            header = struct.pack(">8sI4sII", b"\x89PNG\r\n\x1a\n", 13, b"IHDR", size, size)
            if not files[name].startswith(header):
                parser.error(f"PNG 格式或尺寸异常：{version}/{name}")
        versions[version] = files

    active = next((v for v in VERSIONS if versions[v] == current), None)
    if not args.version:
        for version in VERSIONS:
            print("*" if version == active else " ", version)
        if active is None:
            print("当前资源为自定义版本")
        return
    if active is None:
        parser.error("当前图标有未归档的改动，已停止切换以避免覆盖。")
    if active != args.version:
        try:
            apply(ASSETS, versions[args.version])
            if snapshot(ASSETS) != versions[args.version]:
                raise OSError("写入后校验失败")
        except (OSError, KeyboardInterrupt):
            apply(ASSETS, current)
            raise
    print(f"当前图标：{args.version}")


if __name__ == "__main__":
    main()
