#!/usr/bin/env python3
"""Probe an AWS account for everything the compact+GPU cluster hack needs.

Emits a single JSON document on stdout:

    {
      "region": "us-east-2",
      "account": "123456789012",
      "zones": {"m6i.4xlarge": ["us-east-2a", ...], "g6.4xlarge": [...]},
      "instance_types": {"g6.4xlarge": {"vcpus": 16, "memory_gib": 64,
                                        "gpus": [{"name": "L4", "count": 1,
                                                  "memory_gib": 24}]}},
      "base_domains": ["example.com"],
      "quotas": {"gpu": {"code": "L-DB2E81BA", "limit": 64.0, "needed": 32}},
      "warnings": ["..."]
    }

Every lookup is best-effort: a missing IAM permission becomes a warning, not a
failure, so the playbook can still run with explicitly supplied variables.
"""

import argparse
import json
import sys

# G/VT on-demand vCPU limit (g4/g5/g6/vt1) and standard on-demand vCPU limit.
QUOTA_GPU_ONDEMAND = "L-DB2E81BA"
QUOTA_STANDARD_ONDEMAND = "L-1216C47A"


def probe_zones(ec2, types, out):
    """Availability zones that actually offer each instance type."""
    try:
        paginator = ec2.get_paginator("describe_instance_type_offerings")
        pages = paginator.paginate(
            LocationType="availability-zone",
            Filters=[{"Name": "instance-type", "Values": types}],
        )
        for page in pages:
            for offering in page.get("InstanceTypeOfferings", []):
                out["zones"].setdefault(offering["InstanceType"], []).append(
                    offering["Location"]
                )
        for zones in out["zones"].values():
            zones.sort()
    except Exception as exc:  # noqa: BLE001 - best effort probe
        out["warnings"].append("describe_instance_type_offerings failed: %s" % exc)


def probe_instance_types(ec2, types, out):
    """vCPU / memory / GPU shape of each instance type (for the summary)."""
    try:
        info = ec2.describe_instance_types(InstanceTypes=types)
    except Exception as exc:  # noqa: BLE001
        out["warnings"].append("describe_instance_types failed: %s" % exc)
        return
    for entry in info.get("InstanceTypes", []):
        gpus = []
        for gpu in entry.get("GpuInfo", {}).get("Gpus", []):
            gpus.append(
                {
                    "name": gpu.get("Name", ""),
                    "manufacturer": gpu.get("Manufacturer", ""),
                    "count": gpu.get("Count", 0),
                    "memory_gib": gpu.get("MemoryInfo", {}).get("SizeInMiB", 0) // 1024,
                }
            )
        out["instance_types"][entry["InstanceType"]] = {
            "vcpus": entry.get("VCpuInfo", {}).get("DefaultVCpus", 0),
            "memory_gib": entry.get("MemoryInfo", {}).get("SizeInMiB", 0) // 1024,
            "gpus": gpus,
        }


def probe_base_domains(route53, out):
    """Public Route53 hosted zones — an IPI install needs one as its baseDomain."""
    try:
        paginator = route53.get_paginator("list_hosted_zones")
        for page in paginator.paginate():
            for zone in page.get("HostedZones", []):
                if zone.get("Config", {}).get("PrivateZone"):
                    continue
                out["base_domains"].append(zone["Name"].rstrip("."))
        out["base_domains"].sort()
    except Exception as exc:  # noqa: BLE001
        out["warnings"].append("list_hosted_zones failed: %s" % exc)


def probe_quota(quotas, code, needed, out, key):
    try:
        limit = quotas.get_service_quota(ServiceCode="ec2", QuotaCode=code)["Quota"][
            "Value"
        ]
    except Exception as exc:  # noqa: BLE001
        out["warnings"].append("service quota %s unavailable: %s" % (code, exc))
        return
    out["quotas"][key] = {"code": code, "limit": limit, "needed": needed}
    if needed and limit < needed:
        out["warnings"].append(
            "on-demand vCPU quota %s is %s but this cluster needs %s — request an "
            "increase or the install will stall waiting for instances"
            % (code, int(limit), needed)
        )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--region", required=True)
    parser.add_argument("--cpu-type", required=True)
    parser.add_argument("--gpu-type", required=True)
    parser.add_argument("--gpu-count", type=int, default=2)
    parser.add_argument("--cpu-count", type=int, default=1)
    args = parser.parse_args()

    out = {
        "region": args.region,
        "account": "",
        "zones": {},
        "instance_types": {},
        "base_domains": [],
        "quotas": {},
        "warnings": [],
    }

    try:
        import boto3
    except ImportError:
        out["warnings"].append(
            "boto3 is not installed — AWS discovery skipped; supply "
            "compact_base_domain and compact_zones explicitly"
        )
        print(json.dumps(out))
        return 0

    types = sorted({args.cpu_type, args.gpu_type})
    session = boto3.session.Session(region_name=args.region)

    try:
        out["account"] = session.client("sts").get_caller_identity()["Account"]
    except Exception as exc:  # noqa: BLE001
        print(
            json.dumps({"error": "no usable AWS credentials: %s" % exc}),
            file=sys.stdout,
        )
        return 1

    ec2 = session.client("ec2")
    probe_zones(ec2, types, out)
    probe_instance_types(ec2, types, out)
    probe_base_domains(session.client("route53"), out)

    quotas = session.client("service-quotas")
    gpu_shape = out["instance_types"].get(args.gpu_type, {})
    cpu_shape = out["instance_types"].get(args.cpu_type, {})
    probe_quota(
        quotas,
        QUOTA_GPU_ONDEMAND,
        gpu_shape.get("vcpus", 0) * args.gpu_count,
        out,
        "gpu",
    )
    probe_quota(
        quotas,
        QUOTA_STANDARD_ONDEMAND,
        cpu_shape.get("vcpus", 0) * args.cpu_count,
        out,
        "standard",
    )

    print(json.dumps(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
