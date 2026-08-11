# hack — AWS compact OpenShift cluster with GPUs on 2 of 3 nodes

The rest of this repo installs RHOAI + OGX onto an **existing** cluster. This hack
produces one to install onto: a **compact** OpenShift cluster on AWS — 3 schedulable
control-plane nodes, 0 workers — where **2 of the 3 nodes are GPU instances**.

```
  control plane = the whole cluster (compact: mastersSchedulable, 0 workers)

    master-0   us-east-2a   g6.4xlarge   1x NVIDIA L4 24 GB   <-- GPU
    master-1   us-east-2b   g6.4xlarge   1x NVIDIA L4 24 GB   <-- GPU
    master-2   us-east-2c   m6i.4xlarge  no GPU
```

Two GPU nodes out of three is the interesting shape for RHOAI: it exercises GPU
scheduling and node selection (`roles/gpu_scan`, `pin_model_to_largest_gpu_node`)
in a way a uniformly-GPU cluster does not.

## Usage

```bash
aws configure                              # or: aws sso login
export PULL_SECRET=~/pull-secret.json      # console.redhat.com/openshift/install/pull-secret

./ansible-runner.sh hack-aws-compact-gpu   # ~40-55 min

./ansible-runner.sh install                # RHOAI + OGX onto the new cluster

./ansible-runner.sh hack-aws-compact-gpu --destroy    # when you are done
```

## Where the artifacts go

Everything the install produces lands in `clusters/<cluster name>/` next to this
README — **gitignored**, because it holds cluster credentials:

```
hack/aws-compact-gpu/clusters/
  .pull-secret.json                  # copy of your pull secret, 0600
  .ssh-key.pub                       # copy of your SSH public key
  bin/openshift-install              # cached, matched to compact_ocp_version
  ogx-compact/
    auth/kubeconfig                  # <-- cluster-admin kubeconfig
    auth/kubeadmin-password          # console login
    metadata.json                    # destroy is driven by this file
    install-config.yaml.bak          # what was rendered (create manifests eats the original)
    .openshift_install.log           # full install log
    manifests/ openshift/ cluster-api/
```

The directory is bind-mounted into the container at `/assets`. Point
`OGX_ASSET_ROOT` somewhere else to move it (`export OGX_ASSET_ROOT=~/my-clusters`);
only the in-repo default is gitignored, so keep anything you relocate out of a
git tree.

The playbook prints an install plan and pauses for confirmation before creating
anything billable.

`--yes` (or `-y`) runs the whole thing unattended — it skips that confirmation
and, on an account with several Route53 public hosted zones, takes the first one
instead of prompting. Those are the only two prompts in the create flow, so with
`--yes` it is safe to run without a TTY (CI, `nohup`, a background job):

```bash
./ansible-runner.sh hack-aws-compact-gpu --yes
```

`-e compact_auto_approve=true` is the equivalent long form. `--destroy` needs no
such flag — it is already non-interactive.

## How "2 of 3" is done

An AWS `install-config.yaml` has a **single** `controlPlane` machine pool — one
`platform.aws.type` for all three masters. There is no per-machine knob, so a
heterogeneous control plane cannot be expressed there.

It *can* be expressed one layer down. `create manifests` writes one Machine
manifest per master, and those are ordinary editable YAML:

1. `openshift-install create manifests` — generates one manifest per master, all
   with the non-GPU instance type, in **two** places:
   - `cluster-api/machines/10_inframachine_<infra>-master-N.yaml` (`AWSMachine`) —
     what the installer's own cluster-api controllers use to *create* the EC2
     instance. Patch only the other file and you get a uniform cluster.
   - `openshift/99_openshift-cluster-api_master-machines-N.yaml` (`Machine`) — the
     machine-api object created inside the cluster, which adopts that instance.
     Leave it stale and the cluster describes the wrong instance type.

   They share `metadata.name`, which is how the two are paired.
2. [`files/prepare_manifests.py`](files/prepare_manifests.py) rewrites the instance
   type and root volume size in **both**, for the first 2 machines **whose
   availability zone actually offers the GPU type**. Editing manifests between
   `create manifests` and `create cluster` is the supported customisation path:
   the installer logs `Consuming <asset> from target directory` for files you
   changed, and regenerates anything downstream of them from your edit.
3. The same script sets the generated ControlPlaneMachineSet to
   **`state: Inactive`**. This is the step people miss: an Active CPMS treats the
   control plane as one uniform pool and would roll the GPU masters back to the
   pool's instance type. Inactive, it observes and does nothing.
4. It also asserts `mastersSchedulable: true` in the scheduler manifest.
5. `openshift-install create cluster` consumes those manifests.

Because the CPMS is Inactive, control-plane vertical scaling and automated
replacement are **off** for this cluster. That is the trade for a heterogeneous
control plane, and it is fine for a lab cluster. Activating the CPMS later
(`oc -n openshift-machine-api patch controlplanemachineset cluster --type merge
-p '{"spec":{"state":"Active"}}'`) will replace the GPU masters with whatever the
pool says — don't, unless that is what you want.

## Availability zones

GPU instance types are not offered in every AZ. [`files/aws_probe.py`](files/aws_probe.py)
calls `DescribeInstanceTypeOfferings` and orders `controlPlane.platform.aws.zones`
so the GPU-capable AZs come first — the installer assigns zones round-robin, so
masters 0 and 1 land on GPU hardware. If fewer AZs offer the type than the number
of GPU nodes requested, every master is pinned into the AZ(s) that do, and the
playbook warns that the cluster has no AZ redundancy.

The same probe resolves the Route53 public hosted zone to use as `baseDomain`
(prompting when the account has several) and checks the **G/VT on-demand vCPU
quota** (`L-DB2E81BA`) — the usual reason a GPU install stalls forever is that
quota being 0 on a fresh account.

## Inputs

Resolved by `ansible-runner.sh` on the host and passed into the container:

| Input | Default |
|---|---|
| AWS credentials | `aws configure export-credentials` (supports profiles/SSO), else `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY`, else `~/.aws` mounted read-only |
| `AWS_REGION` | `aws configure get region` |
| `PULL_SECRET` | `./pull-secret.json`, `~/pull-secret.json`, `~/.docker/config.json` |
| `SSH_PUBLIC_KEY` | `~/.ssh/id_ed25519.pub`, `~/.ssh/id_rsa.pub` (optional) |
| `OGX_ASSET_ROOT` | `./hack/aws-compact-gpu/clusters` (gitignored) — install assets, logs, kubeconfig and `metadata.json` live here, bind-mounted at `/assets` |

## Variables

All in [`vars/main.yml`](vars/main.yml), overridable with `-e`:

| Variable | Default | |
|---|---|---|
| `compact_cluster_name` | `ogx-compact` | also names the asset subdirectory |
| `compact_base_domain` | *(discovered)* | Route53 **public** hosted zone |
| `compact_aws_region` | *(from env)* | |
| `compact_gpu_instance_type` | `g6.4xlarge` | 1x L4 24 GB. `g5.4xlarge` = A10G 24 GB, `g6e.4xlarge` = L40S 48 GB |
| `compact_cpu_instance_type` | `m6i.4xlarge` | the non-GPU master |
| `compact_gpu_node_count` | `2` | |
| `compact_control_plane_replicas` | `3` | |
| `compact_root_volume_size` | `200` | GiB |
| `compact_gpu_root_volume_size` | `400` | GiB — model images are large |
| `compact_zones` | *(derived)* | set explicitly to skip AZ discovery |
| `compact_ocp_version` | `openshift_version` (4.22) | installer channel `stable-<version>` |
| `compact_auto_approve` | `false` | skip the confirmation pause |
| `compact_remove_assets` | `false` | destroy: also delete the asset directory |
| `compact_reset_assets` | *(prompted)* | create: clear a non-empty asset directory without being asked |
| `compact_copy_kubeconfig` | `true` | copy the new cluster's kubeconfig to `./kubeconfig` in the repo root |

## Notes

- **Cost.** Two `g6.4xlarge` on-demand run roughly $2–3/hour before storage and
  the load balancers. Destroy the cluster when you are not using it.
- **No `export KUBECONFIG` needed.** The new cluster's kubeconfig is copied to
  `./kubeconfig` in the repo root, which `ansible-runner.sh` falls back to whenever
  `$KUBECONFIG` is unset — so `install`, `gpu-scan` and the rest just find it. A
  kubeconfig already sitting there is kept as `./kubeconfig.bak` (both gitignored),
  and `--destroy` removes `./kubeconfig` again if it is still this cluster's, so
  later commands don't silently address a cluster that no longer exists. Turn the
  whole thing off with `-e compact_copy_kubeconfig=false`.
- **Destroy needs the assets.** `openshift-install destroy` is driven by
  `<asset dir>/metadata.json`. Deleting `$OGX_ASSET_ROOT` before destroying leaves
  orphaned AWS resources that have to be cleaned up by hand (they are all tagged
  `kubernetes.io/cluster/<infraID>`).
- **Every install starts from an empty asset directory.** `create cluster` applies
  everything under `<asset dir>/cluster-api/` verbatim, and those filenames carry the
  infra ID (`10_inframachine_<infraID>-master-N.yaml`), so a second run's machine
  manifests land *next to* the first run's rather than replacing them. The installer
  then waits on both sets; the stale machines have no `Cluster` object, never
  provision, and the install fails with `failed to provision control-plane machines
  within 15m0s` even though the real control plane is up.

  So when the directory is not empty, `tasks/asset_dir.yml` lists what is in it and
  asks before clearing it:

  | what is in the directory | interactive | `--yes` | `-e compact_reset_assets=true` |
  |---|---|---|---|
  | nothing / no directory | proceeds | proceeds | proceeds |
  | leftovers, no `metadata.json` | ENTER to clear | clears | clears |
  | `metadata.json` — a cluster was installed | type `discard` to clear, ENTER aborts | **fails** | clears |

  The last row is deliberate: `metadata.json` is the only thing that can drive
  `openshift-install destroy`, so discarding it orphans that cluster's AWS resources.
  Unattended runs will not make that call for you — destroy it first, or install
  under another name with `-e compact_cluster_name=<name>`.
- **No GPU drivers here.** The hack labels the GPU nodes
  `node-role.kubernetes.io/gpu` and stops. NFD, the NVIDIA GPU operator and the
  ClusterPolicy are installed by `./ansible-runner.sh operators` (or `install`)
  like on any other cluster — one code path for drivers. The first driver build
  takes 10–15 minutes.
- **Compact clusters are tight.** RHOAI, KServe, vLLM and the platform all share
  3 nodes. Don't drop the instance types below 16 vCPU / 64 GiB.
