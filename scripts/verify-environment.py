#!/usr/bin/env python3
"""Verify Colab GPU/CUDA environment, Drive persistence, FFmpeg, and ComfyUI API/nodes."""

import json
import os
import shutil
import subprocess
import sys
import urllib.request


def run_cmd(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, p.stdout.strip(), p.stderr.strip()


def main():
    report = {
        "hostname": os.uname().nodename if hasattr(os, "uname") else "unknown",
        "disk_content": shutil.disk_usage("/content")._asdict() if os.path.exists("/content") else None,
        "drive_mounted": os.path.isdir("/content/drive/MyDrive"),
        "ai_studio_exists": os.path.isdir("/content/drive/MyDrive/AI-Studio"),
    }

    if report["drive_mounted"]:
        report["disk_drive"] = shutil.disk_usage("/content/drive")._asdict()

    rc, out, _ = run_cmd(["nvidia-smi", "--query-gpu=name,memory.total,driver_version", "--format=csv,noheader"])
    report["nvidia_smi"] = out if rc == 0 else f"ERR({rc})"

    rc, out, _ = run_cmd(["ffmpeg", "-version"])
    report["ffmpeg"] = out.splitlines()[0] if rc == 0 and out else f"ERR({rc})"

    # Check torch in ComfyUI venv if available
    venv_py = "/content/ComfyUI/.venv/bin/python"
    py_bin = venv_py if os.path.isfile(venv_py) else sys.executable
    torch_check = (
        "import json, torch; "
        "d={'torch': torch.__version__, 'cuda': torch.version.cuda, 'available': torch.cuda.is_available()}; "
        "\nif d['available']:\n"
        "  d['device']=torch.cuda.get_device_name(0)\n"
        "  d['capability']=list(torch.cuda.get_device_capability(0))\n"
        "  x=torch.randn((256,256), device='cuda', dtype=torch.bfloat16)\n"
        "  y=x @ x\n"
        "  d['bf16_matmul_ok']=bool(torch.isfinite(y).all().item())\n"
        "print(json.dumps(d))"
    )
    rc, out, err = run_cmd([py_bin, "-c", torch_check])
    if rc == 0:
        report["torch"] = json.loads(out)
    else:
        report["torch"] = {"error": err or out}

    # Check ComfyUI API if running
    try:
        with urllib.request.urlopen("http://127.0.0.1:8188/system_stats", timeout=3) as r:
            report["comfyui_system_stats"] = json.loads(r.read().decode())
        with urllib.request.urlopen("http://127.0.0.1:8188/object_info", timeout=5) as r:
            obj = json.loads(r.read().decode())
        h3_nodes = sorted([k for k in obj.keys() if "minimax" in k.lower() or "h3" in k.lower()])
        report["comfyui_node_count"] = len(obj)
        report["comfyui_h3_nodes"] = h3_nodes
    except Exception as e:
        report["comfyui_api"] = f"not reachable: {e}"

    print(json.dumps(report, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()
