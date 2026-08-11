# rhoai-ogx

Install **Red Hat OpenShift AI (RHOAI) 3.5 with OGX** onto an **existing** OpenShift
cluster, entirely with Ansible running inside a Podman container — no local Ansible
install required.

The installer:

1. **Installs the operators** RHOAI/OGX need — Red Hat OpenShift AI (`rhods-operator`),
   Node Feature Discovery, and (only if NVIDIA GPUs are present) the NVIDIA GPU operator.
2. **Asks you which RHOAI "Develop" features to enable** (the DataScienceCluster
   components) and reconciles a `DataScienceCluster` — including **OGX** (the Llama Stack
   API server, the `llamastackoperator` component) and the **Gen AI Playground**.
3. **Scans the cluster for GPUs, picks the largest** (highest per-GPU VRAM) and configures
   it for use.
4. **Suggests 1–2 models that fit that GPU's VRAM, obtains them from Hugging Face** (or a
   Red Hat OCI modelcar), and **serves them** on KServe + vLLM — giving you a ready-to-call
   OpenAI-compatible endpoint. You can also pick the model(s) yourself.

> **What is OGX?** OGX is the OpenAI-compatible **Llama Stack** API server that RHOAI 3.x
> ships as the `llamastackoperator` DataScienceCluster component (its upstream operator was
> renamed `opendatahub-io/ogx-k8s-operator`). Activating it + the Gen AI Playground is what
> "RHOAI with OGX" means.

Based on the Ansible/Podman method from `regional-dr-example`; the RHOAI/GPU/model-serving
logic mirrors the `rhoai-deploy`, `lightspeed-deploy` and `llamastack-deploy` skills.

---

## Prerequisites

- **Podman** on the machine you run this from.
- A running **OpenShift** cluster and a **kubeconfig** with `cluster-admin`.
- A Red Hat **pull secret** on the cluster (`openshift-config/pull-secret`) entitled for
  `registry.redhat.io` — usually already present on supported installs.
- GPU hardware is **optional**: RHOAI + OGX install regardless; model serving is skipped
  (with a clear message) when no GPU is found.

## Quickstart

```bash
export KUBECONFIG=/path/to/kubeconfig     # or copy it to ./kubeconfig
./setup.sh                                # checks podman + builds the container image

./ansible-runner.sh gpu-scan              # see the GPUs and the largest one
./ansible-runner.sh install               # operators -> features -> model serving
./ansible-runner.sh validate              # verify everything
```

Or run the phases individually:

```bash
./ansible-runner.sh operators             # RHOAI + NFD (+ GPU operator if GPUs exist)
./ansible-runner.sh features              # choose "Develop" features + OGX
./ansible-runner.sh models                # auto-fit / choose a model, obtain it, serve it
```

## Commands

| Command | Does |
|---|---|
| `build` | Build the Ansible container image |
| `install` | Full install: operators → features → models |
| `operators` | Install RHOAI + NFD (+ NVIDIA GPU operator if GPUs present) |
| `features` | Interactively choose & enable RHOAI "Develop" features + OGX |
| `gpu-scan` | Scan the cluster for GPUs; report the largest |
| `models` | Auto-fit / choose a model, obtain it, and serve it (KServe + vLLM) |
| `ogx` | Activate OGX / Gen AI Playground only |
| `validate` | Pre-flight + post-install verification summary |
| `devspaces-mcp` | **No RHOAI:** Kubernetes MCP server in-cluster + OpenShift Dev Spaces + Continue — chat with the cluster from a browser IDE. Add `--destroy` to tear it down. See [examples/devspaces-mcp-demo/](examples/devspaces-mcp-demo/) |
| `destroy --destroy` | Remove model serving, OGX, and the DataScienceCluster |
| `hack-aws-compact-gpu` | **hack:** create a cluster to install onto — see below |
| `run <playbook>` | Run an arbitrary playbook |
| `shell` | Shell into the Ansible container |

Any extra flags pass straight through to `ansible-playbook` (`-v`, `--syntax-check`, `-e ...`).

### Don't have a cluster? `hack-aws-compact-gpu`

Everything above needs an existing cluster. [`hack/aws-compact-gpu/`](hack/aws-compact-gpu/)
creates one: a **compact** OpenShift cluster on AWS (3 schedulable control-plane nodes,
0 workers) where **2 of the 3 nodes are GPU instances** — enough to exercise GPU
scheduling and node selection, which a uniformly-GPU cluster does not.

```bash
aws configure                            # or: aws sso login
export PULL_SECRET=~/pull-secret.json

./ansible-runner.sh hack-aws-compact-gpu             # ~40-55 min, prompts before billing
export KUBECONFIG=$PWD/hack/aws-compact-gpu/clusters/ogx-compact/auth/kubeconfig
./ansible-runner.sh install                          # then the normal flow

./ansible-runner.sh hack-aws-compact-gpu --destroy   # GPU instances are billed hourly
```

It needs AWS credentials and a pull secret rather than a kubeconfig, and it stops once the
cluster is up — NFD and the NVIDIA GPU operator are installed by the usual `operators`
step. See [hack/aws-compact-gpu/README.md](hack/aws-compact-gpu/README.md) for how a
heterogeneous control plane is built (install-config cannot express one) and for the
full variable list.

## RHOAI "Develop" features

You pick these interactively (`features`), or non-interactively via
`-e 'rhoai_enabled_features=...'`. Each maps to DataScienceCluster component(s); the
installer only sets the ones your cluster's CRD actually supports (so it works across the
2.x/3.x component renames).

| Feature | Default | Component(s) |
|---|---|---|
| `dashboard` | always on | dashboard |
| `workbenches` | ✅ | workbenches (Jupyter / VS Code / RStudio) |
| `pipelines` | ✅ | aipipelines / datasciencepipelines |
| `model_serving` | ✅ | kserve (required for models & OGX) |
| `model_registry` | ✅ | modelregistry |
| `ogx` | ✅ | llamastackoperator + Gen AI Playground |
| `feature_store` | – | feastoperator |
| `distributed_workloads` | – | ray + kueue + codeflare |
| `training` | – | trainingoperator / trainer |
| `model_monitoring` | – | trustyai (bias / explainability / guardrails) |
| `multimodel_serving` | – | modelmeshserving |
| `nim` | – | NVIDIA NIM |

Selecting `ogx`, `nim`, or `multimodel_serving` auto-enables `model_serving` (they need KServe).

## GPU selection & models

`gpu-scan` enumerates every GPU node, ranks them by **per-GPU VRAM**, and selects the
largest. `models` then computes a **weights budget** (~65% of VRAM × GPU count) and suggests
the largest RedHatAI quantized model that fits (plus the next-smaller alternative). The
InferenceService is pinned to the selected node via `nodeSelector`.

Serve a specific model non-interactively:

```bash
./ansible-runner.sh models \
  -e 'selected_models=RedHatAI/DeepSeek-R1-Distill-Qwen-14B-FP8-dynamic'
```

### Model weights storage

Controlled by `-e model_storage=<mode>` (default `auto`):

| Mode | Behaviour |
|---|---|
| `auto` (default) | Uses external S3 if you provide it; otherwise a **30-second prompt** offers `modelcar` (default) vs `noobaa`. |
| `modelcar` | Pull the Red Hat **OCI modelcar** image — no S3, no download. Falls back to the guaranteed 8B model if a chosen model has no modelcar. |
| `noobaa` | Auto-create an **ODF/Noobaa** ObjectBucketClaim and stage the model from **Hugging Face** into it. |
| `external` | Stage from Hugging Face into a **user-supplied S3** bucket. |

External S3 / Hugging Face token:

```bash
./ansible-runner.sh models -e model_storage=external \
  -e s3_endpoint=https://s3.example.com:9000 -e s3_bucket=ai-bucket \
  -e s3_access_key=... -e s3_secret_key=... -e hf_token=hf_xxx
```

## Configuration

Global defaults live in [`inventory/group_vars/all.yml`](inventory/group_vars/all.yml):
operator channels (auto-resolved when empty), the feature catalog, the model catalog, the
GPU weights-budget fraction, and storage settings. Override any at the CLI with `-e`.

## Layout

```
ansible-runner.sh                 # Podman wrapper + subcommand dispatch
Containerfile / ansible.cfg       # UBI9 image (ansible + oc + kubernetes.core); ansible config
site.yml operators.yml features.yml gpu-scan.yml models.yml validate.yml destroy.yml
inventory/hosts                   # localhost (ansible_connection=local)
inventory/group_vars/all.yml      # channels, feature catalog, model catalog, storage
tasks/resolve_channel.yml         # shared: resolve an operator channel from the catalog
roles/
  preflight/            # oc reachable, cluster-admin, KUBECONFIG
  rhoai_operator/       # rhods-operator Subscription + wait
  nfd/                  # NFD + NodeFeatureDiscovery CR
  gpu_operator/         # NVIDIA GPU operator + ClusterPolicy (only if GPUs)
  datasciencecluster/   # DSCI + DataScienceCluster(features) + OGX + genAiStudio
  gpu_scan/             # rank GPU nodes by VRAM, select the largest
  model_serving/        # auto-fit, storage resolution, HF->S3 staging, KServe/vLLM, OGX
hack/
  aws-compact-gpu/      # hack: CREATE a compact AWS cluster, 2 of 3 nodes with GPUs
  traefik-gateway/      # hack: Traefik Gateway API on its own AWS LB, outside the mesh
```

## Notes

- **Idempotent** — every step checks for existing resources before creating; re-running is safe.
- **Interactive by default, CI-friendly** — prompts only appear when the matching variable is
  undefined; pass it via `-e` to skip the prompt.
- **First GPU-operator install is slow** (10–15 min to build the NVIDIA driver against RHCOS).
- **vLLM endpoints have no auth** — keep predictors in-cluster or front any route with
  oauth-proxy / a gateway.
