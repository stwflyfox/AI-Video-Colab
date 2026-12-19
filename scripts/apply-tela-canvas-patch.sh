#!/usr/bin/env bash
set -euo pipefail

# Remote script executed on Colab VM:
# Auto-check, Drive-cache, and apply Alice414/tela-infinite-canvas patch into Tela-H3-Studio.
# - When auto_update=true (default), checks lightweight patch-manifest.json (~600B) with mirror fallback
#   and validates compatibility (Tela Studio / Engine / canvas_schema) + SHA-256 + HTTPS host allowlist.
# - If the target version is already cached and SHA-256 verified in Google Drive (AI-Studio/Tela-Studio/patches/),
#   reuses Drive archive with zero download.
# - Keeps historical patch zips in Drive without deleting them, and falls back to cached/pinned version on offline errors.

TELA_DIR="${TELA_DIR:-/content/Tela-H3-Studio}"
AI_STUDIO="${AI_STUDIO:-/content/drive/MyDrive/AI-Studio}"
TELA_CFG="${TELA_CFG:-/content/tela-configs/tela-versions.json}"
PATCH_CACHE_DIR="${AI_STUDIO}/Tela-Studio/patches"

if [[ ! -d "${TELA_DIR}/studio/static/canvas" ]]; then
  echo "[CANVAS PATCH] Skip: ${TELA_DIR}/studio/static/canvas not found."
  exit 0
fi

VENV_PY="${TELA_DIR}/.venv/bin/python"
if [[ ! -x "$VENV_PY" ]]; then
  VENV_PY="python3"
fi

"$VENV_PY" - "$TELA_DIR" "$AI_STUDIO" "$TELA_CFG" "$PATCH_CACHE_DIR" << 'PYEOF'
import datetime
import hashlib
import json
import os
import posixpath
import re
import subprocess
import sys
import urllib.request
import zipfile
from pathlib import Path
from urllib.parse import urlparse

tela_dir = Path(sys.argv[1]).resolve()
ai_studio = Path(sys.argv[2])
cfg_path = Path(sys.argv[3])
drive_patch_dir = Path(sys.argv[4])

default_patch = {
    "auto_update": True,
    "manifest_urls": [
        "https://raw.githubusercontent.com/Alice414/tela-infinite-canvas/main/patch-manifest.json",
        "https://cdn.jsdelivr.net/gh/Alice414/tela-infinite-canvas@main/patch-manifest.json",
        "https://cdn.statically.io/gh/Alice414/tela-infinite-canvas/main/patch-manifest.json",
    ],
    "version": "v1.0.4",
    "asset_name": "canvas-patch-v1.0.4.zip",
    "asset_url": "https://github.com/Alice414/tela-infinite-canvas/releases/download/v1.0.4/canvas-patch-v1.0.4.zip",
    "sha256": "a89357c777d40ae1b56dab429a79e6413ad1778e2bd14eff0095918bf49bd049",
    "allowed_prefixes": ["studio/static/canvas/"],
    "skip_paths": ["studio/static/js/modals/system-modals.js"],
}

patch_cfg = dict(default_patch)
if cfg_path.is_file():
    try:
        raw = json.loads(cfg_path.read_text(encoding="utf-8"))
        if isinstance(raw.get("canvas_patch"), dict):
            for k, v in raw["canvas_patch"].items():
                if v is not None:
                    patch_cfg[k] = v
    except Exception as e:
        print(f"[CANVAS PATCH WARN] Failed reading {cfg_path}: {e}; using defaults.", flush=True)

auto_update = bool(patch_cfg.get("auto_update", True))
manifest_urls = [str(u).strip() for u in (patch_cfg.get("manifest_urls") or default_patch["manifest_urls"]) if str(u).strip()]
allowed_prefixes = tuple(str(p).replace("\\", "/") for p in (patch_cfg.get("allowed_prefixes") or ["studio/static/canvas/"]))
skip_paths = {str(p).replace("\\", "/").lstrip("/") for p in (patch_cfg.get("skip_paths") or [])}
allowed_suffixes = {
    ".js", ".css", ".json", ".svg", ".png", ".jpg", ".jpeg", ".webp",
    ".gif", ".ico", ".woff", ".woff2", ".ttf",
}
allowed_download_hosts = {
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "raw.githubusercontent.com",
    "codeload.github.com",
}
forbidden_parts = {"__pycache__", ".git", ".keys", ".env", ".."}
max_download_bytes = 64 * 1024 * 1024
max_uncompressed_bytes = 32 * 1024 * 1024
sha256_re = re.compile(r"^[0-9a-f]{64}$")

if ai_studio.is_dir():
    cache_dir = drive_patch_dir
else:
    cache_dir = Path("/content/tela-patches")
cache_dir.mkdir(parents=True, exist_ok=True)
latest_meta_path = cache_dir / "latest.json"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest().lower()


def parse_semver(ver: str):
    m = re.search(r"(\d+)\.(\d+)\.(\d+)", ver or "")
    return (int(m.group(1)), int(m.group(2)), int(m.group(3))) if m else None


def satisfies_range(version: str, range_text: str) -> bool:
    if not range_text or not version:
        return True
    pv = parse_semver(version)
    if pv is None:
        return True
    for token in range_text.split():
        m = re.match(r"^([<>=!~]+)?(.+)$", token.strip())
        if not m:
            continue
        op, target = m.group(1) or ">=", m.group(2)
        pt = parse_semver(target)
        if pt is None:
            continue
        cmp = (pv > pt) - (pv < pt)
        if op == ">=" and not (cmp >= 0):
            return False
        if op == "<=" and not (cmp <= 0):
            return False
        if op == ">" and not (cmp > 0):
            return False
        if op == "<" and not (cmp < 0):
            return False
        if op in ("=", "==") and not (cmp == 0):
            return False
    return True


def detect_studio_version() -> str:
    app_py = tela_dir / "studio" / "app.py"
    if app_py.is_file():
        try:
            m = re.search(r'^STUDIO_VERSION\s*=\s*"([^"]+)"', app_py.read_text(encoding="utf-8", errors="replace"), re.MULTILINE)
            if m:
                return m.group(1).strip().lstrip("vV")
        except Exception:
            pass
    return ""


def detect_engine_version() -> str:
    tela_bin = tela_dir / "bin" / "tela"
    if tela_bin.is_file():
        try:
            out = subprocess.check_output([str(tela_bin), "--version"], text=True, stderr=subprocess.STDOUT, timeout=5)
            m = re.search(r"(\d+\.\d+\.\d+)", out)
            if m:
                return m.group(1)
        except Exception:
            pass
    return os.environ.get("TELA_ENGINE_TAG", "").strip().lstrip("vV")


def normalize_version_tag(ver: str) -> str:
    clean = str(ver or "").strip().lstrip("vV")
    return f"v{clean}" if clean else ""


def is_trusted_download_url(url: str) -> bool:
    parsed = urlparse((url or "").strip())
    return parsed.scheme == "https" and (parsed.hostname or "").lower() in allowed_download_hosts


def check_manifest_compatibility(manifest: dict) -> tuple[bool, str]:
    compat = manifest.get("compatible") or {}
    if not isinstance(compat, dict):
        return True, ""
    studio_ver = detect_studio_version()
    studio_range = str(compat.get("tela_studio") or compat.get("compatible_tela") or "").strip()
    if studio_ver and studio_range and not satisfies_range(studio_ver, studio_range):
        return False, f"Tela Studio {studio_ver} not in {studio_range}"
    engine_ver = detect_engine_version()
    engine_range = str(compat.get("tela_engine") or "").strip()
    if engine_ver and engine_range and not satisfies_range(engine_ver, engine_range):
        return False, f"Tela Engine {engine_ver} not in {engine_range}"
    schema = compat.get("canvas_schema")
    if schema is not None and int(schema) != 1:
        return False, f"unsupported canvas_schema={schema}"
    return True, ""


def fetch_remote_manifest():
    last_err = None
    for url in manifest_urls:
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "AI-Video-Colab-TelaPatch/1.0", "Accept": "application/json"})
            with urllib.request.urlopen(req, timeout=8) as resp:
                data = json.loads(resp.read(256 * 1024).decode("utf-8"))
            if isinstance(data, dict) and data.get("latest_version"):
                return data, url
        except Exception as e:
            last_err = f"{url}: {e}"
    return None, last_err


def load_cached_latest():
    if not latest_meta_path.is_file():
        return None
    try:
        meta = json.loads(latest_meta_path.read_text(encoding="utf-8"))
        if not isinstance(meta, dict):
            return None
        ver = normalize_version_tag(meta.get("version") or "")
        sha = str(meta.get("sha256") or "").strip().lower()
        name = Path(str(meta.get("asset_name") or f"canvas-patch-{ver}.zip")).name
        zpath = cache_dir / name
        if ver and sha256_re.match(sha) and zpath.is_file() and sha256_file(zpath) == sha:
            return {
                "version": ver,
                "asset_name": name,
                "asset_url": str(meta.get("asset_url") or ""),
                "sha256": sha,
                "files": meta.get("files") if isinstance(meta.get("files"), list) else None,
                "compatible": meta.get("compatible") if isinstance(meta.get("compatible"), dict) else None,
                "source": "drive_latest_cache",
            }
    except Exception:
        pass
    return None


def save_cached_latest(spec: dict) -> None:
    payload = {
        "version": spec["version"],
        "asset_name": spec["asset_name"],
        "asset_url": spec.get("asset_url", ""),
        "sha256": spec["sha256"],
        "files": spec.get("files") or [],
        "compatible": spec.get("compatible") or {},
        "updated_at": datetime.datetime.now().isoformat(timespec="seconds"),
    }
    part = latest_meta_path.with_suffix(".json.part")
    part.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(part, latest_meta_path)


def download_and_verify(spec: dict) -> Path:
    archive_path = cache_dir / spec["asset_name"]
    expected_sha = spec["sha256"]
    if archive_path.is_file():
        actual_sha = sha256_file(archive_path)
        if actual_sha == expected_sha:
            print(f"[CANVAS PATCH] Reusing Drive-cached {spec['asset_name']} ({spec['version']}, SHA-256 verified, no download).", flush=True)
            return archive_path
        print(f"[CANVAS PATCH WARN] Cached {spec['asset_name']} SHA-256 mismatch; re-downloading.", flush=True)

    url = str(spec.get("asset_url") or "").strip()
    if not is_trusted_download_url(url):
        raise RuntimeError(f"Untrusted patch download URL: {url}")

    part_path = archive_path.with_suffix(archive_path.suffix + ".part")
    print(f"[CANVAS PATCH] Downloading {spec['version']} -> {archive_path} ...", flush=True)
    req = urllib.request.Request(url, headers={"User-Agent": "AI-Video-Colab-TelaPatch/1.0"})
    total = 0
    try:
        with urllib.request.urlopen(req, timeout=30) as resp, part_path.open("wb") as out:
            while True:
                buf = resp.read(65536)
                if not buf:
                    break
                total += len(buf)
                if total > max_download_bytes:
                    raise RuntimeError("Patch archive exceeds max download size limit.")
                out.write(buf)
        got_sha = sha256_file(part_path)
        if got_sha != expected_sha:
            part_path.unlink(missing_ok=True)
            raise RuntimeError(f"SHA-256 mismatch for {spec['asset_name']}: expected {expected_sha}, got {got_sha}")
        os.replace(part_path, archive_path)
        print(f"[CANVAS PATCH] Cached new patch {spec['asset_name']} in Drive (SHA-256 verified).", flush=True)
        return archive_path
    except Exception:
        part_path.unlink(missing_ok=True)
        raise


def apply_archive(archive_path: Path, spec: dict) -> None:
    manifest_files = None
    if isinstance(spec.get("files"), list) and spec["files"]:
        manifest_files = {str(f).replace("\\", "/").lstrip("/") for f in spec["files"] if isinstance(f, str) and f}

    with zipfile.ZipFile(archive_path, "r") as zf:
        selected = []
        total_uncompressed = 0
        for info in zf.infolist():
            if info.is_dir():
                continue
            raw_name = info.filename.replace("\\", "/")
            norm = posixpath.normpath(raw_name).lstrip("/")
            if raw_name.startswith("/") or norm.startswith("..") or ":" in norm:
                raise RuntimeError(f"Refusing unsafe archive entry: {info.filename}")
            if set(norm.split("/")) & forbidden_parts:
                raise RuntimeError(f"Refusing forbidden archive entry: {info.filename}")
            if norm in skip_paths:
                continue
            if not any(norm.startswith(pref) for pref in allowed_prefixes):
                raise RuntimeError(f"Refusing non-whitelisted archive entry: {info.filename}")
            if Path(norm).suffix.lower() not in allowed_suffixes:
                raise RuntimeError(f"Refusing non-static archive entry: {info.filename}")
            if manifest_files is not None and norm not in manifest_files:
                raise RuntimeError(f"Archive entry not declared in manifest files: {info.filename}")
            total_uncompressed += info.file_size
            if total_uncompressed > max_uncompressed_bytes:
                raise RuntimeError("Uncompressed archive exceeds safety limit.")
            selected.append((info, norm))

        if not selected:
            raise RuntimeError(f"No whitelisted files found in {archive_path.name}")

        updated = 0
        for info, rel in selected:
            data = zf.read(info)
            data_sha = hashlib.sha256(data).hexdigest().lower()
            target = (tela_dir / rel).resolve()
            target.relative_to(tela_dir)
            if target.is_file() and sha256_file(target) == data_sha:
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            part = target.with_suffix(target.suffix + ".part")
            part.write_bytes(data)
            os.replace(part, target)
            updated += 1

    if updated == 0:
        print(f"[CANVAS PATCH] {spec['version']} already applied ({len(selected)} file(s) up to date).", flush=True)
    else:
        print(f"[CANVAS PATCH] Applied {spec['version']} ({updated}/{len(selected)} file(s) updated).", flush=True)


# Build candidate list in priority order
pinned_ver = normalize_version_tag(patch_cfg.get("version") or "v1.0.4")
pinned_sha = str(patch_cfg.get("sha256") or "").strip().lower()
pinned_spec = None
if pinned_ver and sha256_re.match(pinned_sha):
    pinned_spec = {
        "version": pinned_ver,
        "asset_name": Path(str(patch_cfg.get("asset_name") or f"canvas-patch-{pinned_ver}.zip")).name,
        "asset_url": str(patch_cfg.get("asset_url") or "").strip(),
        "sha256": pinned_sha,
        "files": None,
        "compatible": patch_cfg.get("compatible") if isinstance(patch_cfg.get("compatible"), dict) else {"tela_studio": ">=0.5.4 <0.6.0", "tela_engine": ">=0.5.20", "canvas_schema": 1},
        "source": "pinned_config",
    }

candidates = []
if auto_update:
    manifest, src_or_err = fetch_remote_manifest()
    if manifest is not None:
        ok, reason = check_manifest_compatibility(manifest)
        rem_ver = normalize_version_tag(manifest.get("latest_version") or "")
        rem_sha = str(manifest.get("expected_sha256") or manifest.get("sha256") or "").strip().lower()
        rem_url = str(manifest.get("asset_url") or "").strip()
        if not ok:
            print(f"[CANVAS PATCH WARN] Skip remote {rem_ver or 'unknown'}: incompatible ({reason}); falling back to cached/pinned.", flush=True)
        elif not rem_ver or not sha256_re.match(rem_sha) or not is_trusted_download_url(rem_url):
            print(f"[CANVAS PATCH WARN] Remote manifest incomplete or untrusted URL; falling back to cached/pinned.", flush=True)
        else:
            print(f"[CANVAS PATCH] Manifest check OK: latest={rem_ver} (via {urlparse(src_or_err).hostname})", flush=True)
            candidates.append({
                "version": rem_ver,
                "asset_name": f"canvas-patch-{rem_ver}.zip",
                "asset_url": rem_url,
                "sha256": rem_sha,
                "files": manifest.get("files") if isinstance(manifest.get("files"), list) else None,
                "compatible": manifest.get("compatible") if isinstance(manifest.get("compatible"), dict) else None,
                "source": "remote_manifest",
            })
    else:
        print(f"[CANVAS PATCH WARN] Manifest check unavailable ({src_or_err}); falling back to Drive cache/pinned.", flush=True)

    cached_latest = load_cached_latest()
    if cached_latest is not None:
        ok_c, reason_c = check_manifest_compatibility({"compatible": cached_latest.get("compatible") or {}})
        if ok_c:
            candidates.append(cached_latest)
        else:
            print(f"[CANVAS PATCH WARN] Skip Drive-cached {cached_latest['version']}: incompatible ({reason_c}).", flush=True)

if pinned_spec is not None:
    ok_p, reason_p = check_manifest_compatibility({"compatible": pinned_spec.get("compatible") or {}})
    if ok_p:
        candidates.append(pinned_spec)
    else:
        print(f"[CANVAS PATCH WARN] Skip pinned {pinned_spec['version']}: incompatible ({reason_p}).", flush=True)

# Deduplicate by (version, sha256) preserving priority
seen_keys = set()
ordered_candidates = []
for c in candidates:
    key = (c["version"], c["sha256"])
    if key not in seen_keys:
        seen_keys.add(key)
        ordered_candidates.append(c)

applied_ok = False
for spec in ordered_candidates:
    try:
        archive = download_and_verify(spec)
        apply_archive(archive, spec)
        if spec["source"] in ("remote_manifest", "pinned_config"):
            save_cached_latest(spec)
        applied_ok = True
        break
    except Exception as e:
        print(f"[CANVAS PATCH WARN] Failed applying {spec['version']} ({spec['source']}): {e}", flush=True)

if not applied_ok:
    print("[CANVAS PATCH WARN] No canvas patch could be applied; continuing with built-in canvas assets.", flush=True)
PYEOF
