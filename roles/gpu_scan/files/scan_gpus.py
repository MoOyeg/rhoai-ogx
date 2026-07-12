#!/usr/bin/env python3
"""Emit a JSON list of the cluster's GPU nodes.

For every node advertising an allocatable accelerator (nvidia.com/gpu or
amd.com/gpu) we report the accelerator vendor, product name, per-GPU VRAM in
MiB (from the GPU-Feature-Discovery labels), and the allocatable count.
"""
import json
import subprocess
import sys


def label(node, key):
    return node.get("metadata", {}).get("labels", {}).get(key)


def main():
    out = subprocess.run(
        ["oc", "get", "nodes", "-o", "json"],
        capture_output=True, text=True,
    )
    if out.returncode != 0:
        sys.stderr.write(out.stderr)
        print("[]")
        return
    nodes = json.loads(out.stdout).get("items", [])
    gpus = []
    for n in nodes:
        name = n["metadata"]["name"]
        alloc = n.get("status", {}).get("allocatable", {})
        for vendor, res in (("nvidia", "nvidia.com/gpu"), ("amd", "amd.com/gpu")):
            if res not in alloc:
                continue
            try:
                count = int(alloc[res])
            except (TypeError, ValueError):
                count = 0
            if count <= 0:
                continue
            if vendor == "nvidia":
                product = label(n, "nvidia.com/gpu.product") or "unknown"
                mem = label(n, "nvidia.com/gpu.memory")
            else:
                product = label(n, "amd.com/gpu.product-name") or "unknown"
                mem = label(n, "amd.com/gpu.vram")
            try:
                mem_mib = int(mem)
            except (TypeError, ValueError):
                mem_mib = 0
            gpus.append({
                "node": name,
                "vendor": vendor,
                "product": product,
                "memory_mib": mem_mib,
                "count": count,
            })
    print(json.dumps(gpus))


if __name__ == "__main__":
    main()
