#!/usr/bin/env python3
"""把 eBadge 的大资源打成一个**整包**，供 Release 作为单个资产发布。

包里就三样东西：
    ebadge-assets-pack.zip
      ├── manifest.json        # 逐文件清单（安装后校验用）
      ├── fonts/...            # 来自 assets/pack/fonts（不打进 APK）
      └── example/...          # 来自 assets/example

同时在 zip 旁边写一个 `ebadge-assets-pack.json`（只有 tag + body），给本地调试的
`ASSET_BASE_URL` 假源用；正式发布时把打印出来的 `EBADGE-ASSETS:` 那一行贴进
Release body 即可 —— 版本号只有这一个真相，不靠资产名区分版本。

用法（本地与 CI 同一份脚本）：
    python tool/pack_assets.py --out build/asset-pack --version 1 --min-app 0.8.24
"""

import argparse
import hashlib
import json
import os
import sys
import zipfile

# 打进资源包的目录：包内路径 -> 仓库内目录
ENTRIES = {
    # 字体**不进 APK**（pubspec 里没有 assets/pack），只随资源包下发。
    "fonts": "assets/pack/fonts",
    "example": "assets/example",
}

FORMAT = 1
ZIP_NAME = "ebadge-assets-pack.zip"


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def collect(root):
    files = []
    for arc_dir, src_dir in ENTRIES.items():
        base = os.path.join(root, src_dir)
        if not os.path.isdir(base):
            print("warn: %s 不存在，跳过" % src_dir, file=sys.stderr)
            continue
        for dirpath, _dirnames, filenames in os.walk(base):
            for name in sorted(filenames):
                src = os.path.join(dirpath, name)
                rel = os.path.relpath(src, base).replace(os.sep, "/")
                files.append(("%s/%s" % (arc_dir, rel), src))
    return files


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True, help="输出目录")
    ap.add_argument("--version", required=True, type=int, help="资源包版本号")
    ap.add_argument("--min-app", required=True, help="最低 App 版本，如 0.8.24")
    ap.add_argument("--root", default=".", help="仓库根目录")
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)
    files = collect(args.root)
    if not files:
        print("error: 没有可打包的文件", file=sys.stderr)
        return 1

    manifest = {
        "format": FORMAT,
        "pack": args.version,
        "minApp": args.min_app,
        "files": [],
    }
    for arc, src in files:
        manifest["files"].append(
            {"path": arc, "size": os.path.getsize(src), "sha256": sha256_of(src)}
        )

    zip_path = os.path.join(args.out, ZIP_NAME)

    def fixed_info(name):
        # 固定时间戳 = 可复现的字节：同一份输入两次打包必须给出同一个 sha256，
        # 否则"本地算的 sha"和"CI 算的 sha"永远对不上，人也没法复核上传的包。
        info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        return info

    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        z.writestr(
            fixed_info("manifest.json"),
            json.dumps(manifest, ensure_ascii=False, indent=2),
        )
        for arc, src in files:
            with open(src, "rb") as f:
                z.writestr(fixed_info(arc), f.read())

    zip_sha = sha256_of(zip_path)
    zip_size = os.path.getsize(zip_path)
    body = (
        "EBADGE-ASSETS: pack=%d minApp=%s channel=stable sha256=%s"
        % (args.version, args.min_app, zip_sha)
    )

    # 本地调试用的假源（ASSET_BASE_URL 指向这个目录即可）。
    with open(
        os.path.join(args.out, "ebadge-assets-pack.json"), "w", encoding="utf-8"
    ) as f:
        json.dump(
            {"tag": "v%s" % args.min_app, "body": body},
            f,
            ensure_ascii=False,
            indent=2,
        )

    print("packed %d files -> %s" % (len(files), zip_path))
    print("size=%d bytes (%.2f MiB)" % (zip_size, zip_size / 1048576))
    print("sha256=%s" % zip_sha)
    print()
    print("把下面这一行贴进 Release body（正式包 channel=stable）：")
    print(body)
    return 0


if __name__ == "__main__":
    sys.exit(main())
