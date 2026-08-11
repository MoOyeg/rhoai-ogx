#!/usr/bin/env python3
"""Make an installer manifest set *heterogeneous*.

install-config.yaml has exactly one `controlPlane` machine pool, so it cannot
describe a control plane where only some nodes have GPUs. The manifests written
by `openshift-install create manifests` can, because there is one manifest per
master. Two of them, and both matter:

  cluster-api/machines/10_inframachine_<infra>-master-N.yaml   (AWSMachine)
      What the installer's own cluster-api controllers use to CREATE the EC2
      instance. Patching only the other file yields a uniform cluster.

  openshift/99_openshift-cluster-api_master-machines-N.yaml    (Machine)
      The machine-api object created inside the cluster, which adopts that
      instance. Left stale, the cluster would describe the wrong instance type.

They share metadata.name, which is how the two are paired here. Pre-4.16
(terraform) asset sets have no cluster-api directory; that is handled.

This script:
  1. gives the first N control-plane machines whose availability zone actually
     offers the GPU instance type that type (plus a bigger root volume), in both
     manifests,
  2. flips the generated ControlPlaneMachineSet to `state: Inactive` so the CPMS
     operator does not roll the GPU masters back to the uniform pool spec,
  3. asserts mastersSchedulable — a compact cluster runs workloads on the masters.

Emits a JSON summary on stdout.
"""

import argparse
import glob
import json
import os
import sys

import yaml

MASTER_GLOB = "openshift/99_openshift-cluster-api_master-machines-*.yaml"
CAPI_GLOB = "cluster-api/machines/10_inframachine_*.yaml"
CPMS_FILE = "openshift/99_openshift-machine-api_master-control-plane-machine-set.yaml"
SCHEDULER_FILE = "manifests/cluster-scheduler-02-config.yml"


def load(path):
    with open(path) as handle:
        return yaml.safe_load(handle)


def dump(path, doc):
    with open(path, "w") as handle:
        yaml.safe_dump(doc, handle, default_flow_style=False, sort_keys=False)


def read_masters(asset_dir):
    """The machine-api Machine manifests — these carry the authoritative AZ."""
    masters = []
    for path in sorted(glob.glob(os.path.join(asset_dir, MASTER_GLOB))):
        doc = load(path)
        value = doc["spec"]["providerSpec"]["value"]
        masters.append(
            {
                "path": path,
                "doc": doc,
                "name": doc["metadata"]["name"],
                "zone": value.get("placement", {}).get("availabilityZone", ""),
                "type": value.get("instanceType", ""),
            }
        )
    return masters


def read_capi_machines(asset_dir):
    """AWSMachine manifests keyed by name (the bootstrap node is not a master)."""
    machines = {}
    for path in glob.glob(os.path.join(asset_dir, CAPI_GLOB)):
        doc = load(path)
        name = doc.get("metadata", {}).get("name", "")
        if name:
            machines[name] = {"path": path, "doc": doc}
    return machines


def patch_machine(master, gpu_type, root_volume_gb):
    """machine-api Machine: providerSpec.value."""
    value = master["doc"]["spec"]["providerSpec"]["value"]
    value["instanceType"] = gpu_type
    if root_volume_gb:
        for device in value.get("blockDevices", []):
            if "ebs" in device:
                device["ebs"]["volumeSize"] = int(root_volume_gb)
    dump(master["path"], master["doc"])


def patch_awsmachine(machine, gpu_type, root_volume_gb):
    """cluster-api AWSMachine: the one the installer actually provisions from."""
    spec = machine["doc"]["spec"]
    spec["instanceType"] = gpu_type
    if root_volume_gb and "rootVolume" in spec:
        spec["rootVolume"]["size"] = int(root_volume_gb)
    dump(machine["path"], machine["doc"])


def deactivate_cpms(asset_dir, result):
    path = os.path.join(asset_dir, CPMS_FILE)
    if not os.path.exists(path):
        result["cpms"] = "absent"
        return
    doc = load(path)
    doc.setdefault("spec", {})["state"] = "Inactive"
    dump(path, doc)
    result["cpms"] = "Inactive"


def force_masters_schedulable(asset_dir, result):
    path = os.path.join(asset_dir, SCHEDULER_FILE)
    if not os.path.exists(path):
        result["masters_schedulable"] = "absent"
        return
    doc = load(path)
    doc.setdefault("spec", {})["mastersSchedulable"] = True
    dump(path, doc)
    result["masters_schedulable"] = True


def fail(message):
    print(json.dumps({"error": message}))
    return 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--dir", required=True, help="installer asset directory")
    parser.add_argument("--gpu-type", required=True)
    parser.add_argument("--gpu-count", type=int, default=2)
    parser.add_argument(
        "--gpu-zones",
        default="",
        help="comma-separated AZs that offer the GPU type; empty = no constraint",
    )
    parser.add_argument("--gpu-root-volume", type=int, default=0)
    args = parser.parse_args()

    masters = read_masters(args.dir)
    if not masters:
        return fail("no control-plane Machine manifests in %s" % args.dir)

    capi_machines = read_capi_machines(args.dir)

    gpu_zones = [zone for zone in args.gpu_zones.split(",") if zone]
    eligible = [m for m in masters if not gpu_zones or m["zone"] in gpu_zones]
    if len(eligible) < args.gpu_count:
        return fail(
            "only %d of %d control-plane machines are in an AZ that offers %s (%s) "
            "— need %d"
            % (
                len(eligible),
                len(masters),
                args.gpu_type,
                ",".join(gpu_zones) or "any",
                args.gpu_count,
            )
        )

    targets = {m["name"] for m in eligible[: args.gpu_count]}
    # An asset set that has cluster-api machines but is missing the counterpart for
    # a target would provision that master with the pool's instance type.
    if capi_machines:
        missing = sorted(name for name in targets if name not in capi_machines)
        if missing:
            return fail(
                "no cluster-api AWSMachine manifest for %s — refusing to patch only "
                "half of the machine definitions" % ", ".join(missing)
            )

    result = {
        "gpu": [],
        "cpu": [],
        "cpms": "",
        "masters_schedulable": "",
        "capi_patched": 0,
    }
    for master in masters:
        if master["name"] not in targets:
            result["cpu"].append(
                {"name": master["name"], "zone": master["zone"], "type": master["type"]}
            )
            continue
        patch_machine(master, args.gpu_type, args.gpu_root_volume)
        capi = capi_machines.get(master["name"])
        if capi:
            patch_awsmachine(capi, args.gpu_type, args.gpu_root_volume)
            result["capi_patched"] += 1
        result["gpu"].append(
            {"name": master["name"], "zone": master["zone"], "type": args.gpu_type}
        )

    deactivate_cpms(args.dir, result)
    force_masters_schedulable(args.dir, result)
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
