# CLAUDE.md — Project Intelligence

## Project Overview
- Ansible-in-Podman installer for **RHOAI 3.5 + OGX** on an **existing** OpenShift cluster.
- Mechanism copied from `regional-dr-example` (ansible-runner.sh + Containerfile + inventory
  + group_vars). RHOAI/GPU/model-serving logic mirrors the `rhoai-deploy`,
  `lightspeed-deploy`, and `llamastack-deploy` skills.
- **OGX** = the Llama Stack API server, shipped in RHOAI 3.x as the DataScienceCluster
  component `llamastackoperator` (upstream operator renamed `opendatahub-io/ogx-k8s-operator`).
  Activating OGX = set `llamastackoperator: Managed` + `OdhDashboardConfig.genAiStudio: true`.

## Key Architecture Decisions
- **Existing cluster only** — connects via mounted `KUBECONFIG`; never provisions a cluster.
- **One local host** (`inventory/hosts`: `localhost ansible_connection=local`). Everything
  runs in-container and talks to the cluster via `kubernetes.core.k8s`/`k8s_info` + `oc`.
- **Interactive by default, CI-overridable**: prompts (`ansible.builtin.pause`) are guarded
  by `when: <var> is not defined`, so `-e <var>=...` bypasses them entirely.
- **Version-aware DataScienceCluster**: the `datasciencecluster` role reads the live DSC CRD
  openAPI schema and only sets `managementState` on component keys the cluster actually
  exposes — survives the 2.x↔3.x renames (datasciencepipelines→aipipelines, etc.).
- **Feature catalog** in `group_vars/all.yml` maps friendly feature → candidate component
  key(s). `rhoai_features_requiring_kserve` auto-forces `model_serving` on.
- **Largest GPU** = highest per-GPU VRAM (from `nvidia.com/gpu.memory` GFD label, nvidia-smi
  fallback), ranked in `roles/gpu_scan/files/scan_gpus.py`. Weights budget = VRAM×0.65×count.
- **Model storage** resolved in `roles/model_serving/tasks/resolve_storage.yml`:
  external S3 (if provided) → else 30s timed prompt `modelcar` (default) vs `noobaa`.
  `model_storage=modelcar|noobaa|external` forces a mode.

## File Structure
- `ansible-runner.sh` — entrypoint: build, install, operators, features, gpu-scan, models,
  ogx, validate, destroy (`--destroy` guard), run, shell. Mounts `$KUBECONFIG` → `/workspace/.kubeconfig`.
- `site.yml` imports `operators.yml` → `features.yml` → `models.yml` (facts persist across plays).
- `tasks/resolve_channel.yml` — shared: resolve an operator's defaultChannel from the
  packagemanifest, filtered by catalog label (redhat-operators vs certified-operators).
- `roles/` — preflight, rhoai_operator, nfd, gpu_operator, datasciencecluster, gpu_scan,
  model_serving. Manifests are Jinja templates under each role's `templates/`.

## Conventions
- Channels auto-resolve when the `*_channel` var is empty (via `tasks/resolve_channel.yml`);
  pin only when necessary. NVIDIA GPU operator lives in **certified-operators**, not redhat-operators.
- KServe uses `defaultDeploymentMode: RawDeployment` + `serving: Removed` (no Knative) → the
  predictor DNS is `<isvc>-predictor.<ns>.svc.cluster.local:8080`.
- Serving namespace gets `modelmesh-enabled: "false"` to force KServe raw-deployment.
- A vLLM `ServingRuntime` is created **per model** (`vllm-<served_name>`) so each gets the
  correct `--tool-call-parser` (llama3_json for Llama-based, hermes for Qwen-based).
- `--served-model-name={{.Name}}` in the runtime is a Go template vLLM fills from the ISVC
  name; that name must equal any OGX `INFERENCE_MODEL`.
- S3 secret `AWS_S3_ENDPOINT` / `serving.kserve.io/s3-endpoint` is **bare host:port** (no
  scheme) — KServe prepends the scheme from the `s3-usehttps` annotation.

## Common Commands
```bash
export KUBECONFIG=/path/to/kubeconfig
./ansible-runner.sh build
./ansible-runner.sh gpu-scan
./ansible-runner.sh install
./ansible-runner.sh features -e 'rhoai_enabled_features=dashboard,workbenches,model_serving,ogx'
./ansible-runner.sh models -e 'selected_models=RedHatAI/Meta-Llama-3.1-8B-Instruct-FP8-dynamic' -e model_storage=modelcar
./ansible-runner.sh validate
./ansible-runner.sh destroy --destroy         # add -e destroy_operators=true to remove operators too
```

## Known Issues / Gotchas
- `oc image info` on a modelcar can fail on auth (not just "missing"); modelcar mode then
  falls back to the guaranteed 8B model — use `model_storage=noobaa` to serve an exact model
  from Hugging Face instead.
- First NVIDIA GPU-operator rollout takes 10–15 min (kernel driver build).
- The DSCInitialization is created minimal + version-safe (`serviceMesh: Removed`) only when
  none exists; an existing DSCI is left untouched.
- `destroy` leaves operators installed unless `-e destroy_operators=true`.
