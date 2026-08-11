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
  ogx, validate, destroy (`--destroy` guard), hack-aws-compact-gpu, run, shell. Mounts
  `$KUBECONFIG` → `/workspace/.kubeconfig`.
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

## Gen AI Playground discovery (non-obvious)
- The dashboard **Gen AI Studio** ships as a `gen-ai-ui` sidecar in the `rhods-dashboard`
  pod, served under `/gen-ai`. Enable the nav with `OdhDashboardConfig.genAiStudio: true`.
- Its BFF lists servers **per project** with exactly: `List(LlamaStackDistribution,
  namespace=<project>, labelSelector opendatahub.io/dashboard=true)`. The filter is on a
  label **on the LlamaStackDistribution object itself** — an unlabeled LSD is invisible in
  the playground even when `Ready`. The playground's own deploy flow names its server
  `lsd-genai-playground`; ours is `rhoai-ogx` and works as long as it carries the label.
- So the LSD needs `opendatahub.io/dashboard: "true"` AND its namespace must be a dashboard
  project (also `opendatahub.io/dashboard=true`). Both are set by `ogx_distribution.yml` /
  `llamastackdistribution.yaml.j2`.
- `ogx_namespace` defaults to **`ai-examples`** (shared with the RAG/pipeline/Elyra/MCP
  examples) so the playground offers one "AI examples" project holding server + model +
  examples. `destroy.yml` deletes OGX resources by name and only drops the namespace when
  dedicated (`-e ogx_delete_namespace=true` and not a shared examples ns).
- **Playground vector store** needs an embedding model the BFF hardcodes:
  `sentence-transformers/ibm-granite/granite-embedding-125m-english` (768-dim, see the BFF's
  `DefaultEmbeddingModel`). `ogx_run_config.yaml.j2` always registers it — a mismatch yields
  `Model '<id>' not found`. Overridable via `ogx_embedding_*` vars.
- **Playground model availability**: a model shows "unavailable" unless a Ready
  `InferenceService` exists **in the selected project**, labeled `opendatahub.io/genai-asset=true`,
  **named exactly the model id minus its provider prefix** (`AAModel.ModelID == isvc.Name`;
  the LSD id `vllm-inference/<name>` splits on the first `/`). Production always takes this
  path — `isCustomLSD` is only true when the BFF has a hardcoded `LlamaStackURL` env. So keep
  `serving_namespace == ogx_namespace` and the ISVC carries the `genai-asset` label (both set).
- **Shared-namespace NetworkPolicy trap**: the OGX router-ingress policy
  (`allow-openshift-ingress-to-ogx`) MUST scope its `podSelector` to the OGX server pods
  (`app.kubernetes.io/instance: rhoai-ogx`). An empty `podSelector: {}` selects every pod in
  the project and ingress-isolates them — silently blocking OGX→vLLM predictor traffic
  (chat times out) and anything else in the shared project.

## hack/aws-compact-gpu — creating a cluster (non-obvious)
- The only escape from "existing cluster only": creates a **compact** AWS cluster (3
  schedulable masters, 0 workers) with **GPUs on 2 of the 3**. Needs AWS creds + a pull
  secret, NOT a kubeconfig — `run_ansible` honours `KUBECONFIG_OPTIONAL=1`, and
  `prepare_aws_hack` resolves creds on the host (`aws configure export-credentials`, so
  `~/.aws` is never relabelled) and bind-mounts `$OGX_ASSET_ROOT` (default
  `hack/aws-compact-gpu/clusters/`, gitignored) at `/assets`. The new cluster's
  kubeconfig is `<asset root>/<cluster name>/auth/kubeconfig`, and `post_install.yml`
  copies it to `/workspace/kubeconfig` — the repo root, which `resolve_kubeconfig`
  falls back to when `$KUBECONFIG` is unset, so the follow-up commands need no
  export. Any kubeconfig already there is preserved as `kubeconfig.bak`; `destroy.yml`
  removes the repo-root copy only when its checksum still matches the destroyed
  cluster's.
- **install-config cannot express a heterogeneous control plane** — one `controlPlane`
  machine pool, one instance type. It is done between `create manifests` and
  `create cluster`, and **two** manifest sets must be patched or the result is silently
  uniform: `cluster-api/machines/10_inframachine_*-master-N.yaml` (`AWSMachine` — what
  actually provisions the EC2 instance) **and**
  `openshift/99_openshift-cluster-api_master-machines-N.yaml` (`Machine` — the in-cluster
  object that adopts it). They pair on `metadata.name`.
- The generated **ControlPlaneMachineSet must be set `state: Inactive`**, or the CPMS
  operator treats the control plane as one uniform pool and rolls the GPU masters back.
  The trade is no automated control-plane replacement/vertical scaling on that cluster.
- GPU instance types are not offered in every AZ. `files/aws_probe.py` orders
  `controlPlane.platform.aws.zones` GPU-capable-first (the installer assigns zones
  round-robin, so masters 0/1 land on GPU hardware) and checks the G/VT on-demand vCPU
  quota `L-DB2E81BA` — 0 on fresh accounts, and the usual reason a GPU install stalls.
- A pull secret read with `slurp | b64decode` must be `from_json`'d into a mapping and
  re-serialised with `| to_json` in the template: set_fact coerces a JSON *string* back
  into a dict, which then renders as a Python repr (single quotes) and is neither JSON
  nor valid YAML.
- **The asset dir must be empty at the start of every install.** `create cluster` applies
  all of `<dir>/cluster-api/` verbatim, and only that half of the machine manifests carries
  the infra ID in its filename (`10_inframachine_<infraID>-master-N.yaml`), so a re-run's
  files accumulate beside the previous run's instead of overwriting them (the
  `openshift/99_..._master-machines-N.yaml` counterparts do overwrite). The installer waits
  on the union; the stale machines have no `Cluster` object, never provision, and the
  install dies on `failed to provision control-plane machines within 15m0s` — with a healthy
  control plane already running. `tasks/asset_dir.yml` (imported by preflight) prompts when
  the dir is non-empty and `install_config.yml` does the wipe. `compact_reset_assets` is
  intentionally **not** defaulted in `vars/main.yml` — the prompts are guarded by
  `is not defined`, the repo's usual prompt idiom. A dir holding `metadata.json` needs a
  typed `discard`, and `--yes` fails there rather than orphaning a live cluster's AWS
  resources. Leftovers are easy to create: `--destroy` keeps the dir unless
  `compact_remove_assets=true`.
- The installer **appends** to `.openshift_install.log` across runs, so a stale dir also
  yields one log spanning several installs — always check the timestamps before reading it.
- A `create cluster` that times out on provisioning is not necessarily a dead cluster: the
  bootstrap+masters keep going on their own. `wait-for bootstrap-complete` → `wait-for
  install-complete` usually salvages it, but `destroy bootstrap` will NOT work (it needs the
  ephemeral CAPI `AWSCluster` object, which died with the run) — terminate the
  `<infraID>-bootstrap` EC2 instance by hand instead.

## Dev Spaces + Kubernetes MCP demo (non-obvious)
- `./ansible-runner.sh devspaces-mcp` is the one feature in this repo that is **completely
  RHOAI-free** — no DSC, no KServe, no `OdhDashboardConfig`, no LlamaStack. It deploys
  `containers/kubernetes-mcp-server` and drives it from Dev Spaces via the Continue
  extension. `roles/devspaces_mcp/`, `devspaces-mcp{,-destroy}.yml`.
- Image is `quay.io/containers/kubernetes_mcp_server` — **underscores**;
  `.../kubernetes-mcp-server` does not exist. The image ENTRYPOINT *is* the binary
  (`USER 65532`), so the Deployment passes `args:` only — a `command:` breaks it.
- In its `config.toml`, **`port` is a string** (`port = "8080"`), not an int. The server
  re-reads config only on **SIGHUP**, so the Deployment carries a checksum annotation of the
  rendered ConfigMap — without it a `toolsets`/`read_only` edit applies to nothing while the
  play still reports success.
- HTTP routes are exactly `/mcp` (streamable-HTTP), `/sse`, `/message`, `/healthz`, `/stats`,
  `/metrics`. Probe **`/healthz`** — a `GET /mcp` is 405 and would fail a probe. A JSON-RPC
  POST needs **both** `Accept: application/json, text/event-stream` (json alone → 406) and
  `protocolVersion: "2025-06-18"`. With `stateless = true` no `Mcp-Session-Id` is needed.
- `cluster_provider_strategy = "in-cluster"` makes the server use its **own** SA
  (`cluster-reader`), so an inbound bearer token is ignored — `require_oauth` is off. Hence
  **no Route**, plus a NetworkPolicy admitting only Dev Spaces user namespaces.
- Two Dev Spaces mechanisms deliver the config, and they compose because che-operator does
  **not** strip labels/annotations on sync:
  1. che-operator's `WorkspacesConfigReconciler` replicates any ConfigMap/Secret in the Che
     namespace labelled `app.kubernetes.io/part-of: che.eclipse.org` +
     `app.kubernetes.io/component: workspaces-config` into **every** user namespace.
     "User namespace" means one **Che itself provisioned for a logged-in user** — the
     operator's namespace cache keys on the owner-uid/username metadata it stamps, so
     hand-labelling a namespace with `component: workspaces-namespace` does NOT get it
     synced (verified live) — there is no way to test replication from the CLI, it needs
     a real dashboard login. Once a login DID provision `che-<user>-devspaces`, both
     objects replicated correctly, contents intact — so the mechanism is confirmed.
  2. DevWorkspace Operator automounts anything also carrying
     `controller.devfile.io/mount-to-devworkspace` + `watch-secret`/`watch-configmap`.
  So one object can be both replicated cluster-wide *and* mounted into every workspace pod.
- `controller.devfile.io/mount-as` must be **`subpath`**, not `file`: `file` mounts the whole
  directory read-only and Continue cannot write its index/session DBs into `~/.continue`.
  subpath mounts one key (`mountPath=<path>/<key>`, `subPath=<key>`).
  `mount-on-start: "true"` avoids restarting every running workspace — the trade is that
  users must restart to pick a change up.
- che-code's launcher reads a ConfigMap named exactly **`vscode-editor-configurations`** from
  `$DEVWORKSPACE_NAMESPACE` (keys `settings.json`/`extensions.json`/`product.json`), and
  `extensions.autoInstallRecommendations` defaults to **true**, so a recommendation really
  installs. But it **skips `extensions.json` entirely when the workspace has no
  `.code-workspace` file** — hence the duplicate `.vscode/extensions.json` in the demo repo.
- **Continue autodetects tool support from the MODEL NAME.** A custom `--served-model-name` is
  not on its list, so `capabilities: [tool_use]` in the model block is **mandatory** or agent
  mode hides every MCP tool. MCP is also **agent-mode only** — not Chat, not Plan.
- `CheCluster.spec.components.pluginRegistry.openVSXURL: ""` **disables** the marketplace — it
  does not mean "use the default". For disconnected, point it at a mirror or enable
  `spec.components.openVSXRegistry.enable`.
- **A Service named `vllm` breaks vLLM.** Kubernetes injects `<SERVICE_NAME>_PORT`
  env vars for every Service in the namespace, so `Service/vllm` yields
  `VLLM_PORT=tcp://172.30.x.x:8000` — and vLLM reads its own `VLLM_PORT` as an int:
  `ValueError: invalid literal for int() with base 10: 'tcp://...'` -> EngineCore
  init fails -> CrashLoopBackOff, with the real cause buried ~40 traceback lines
  above the visible error. The vLLM pod spec therefore sets
  **`enableServiceLinks: false`**, which kills the whole class of collision rather
  than just renaming around this one. KServe never hits it (its Service is
  `<isvc>-predictor`), so it is specific to the raw-Deployment path. Hit live on
  ogx-compact.
- The LLM ladder (`resolve_llm.yml`) reuses `gpu_scan` + `model_catalog` (so `tool_parser`
  comes along free) and serves via a **plain Deployment** — no ServingRuntime/InferenceService.
  Weights arrive through a **modelcar initContainer** (`registry.redhat.io` is already in the
  cluster's global pull secret), so no huggingface.co egress. `--enable-auto-tool-choice` +
  a matching `--tool-call-parser` are load-bearing: without them vLLM returns the tool call as
  prose and Continue's agent loop stalls.
- The Dev Spaces Subscription goes in **`openshift-operators`** (it installs AllNamespaces and
  that namespace already has a cluster-scoped OperatorGroup). An OwnNamespace OperatorGroup
  would land the CSV in `UnsupportedOperatorGroup/Failed`.

## Operator install order on a shared cluster (learned the hard way)
- **`openshift-operators` is a shared InstallPlan namespace.** OLM resolves ONE InstallPlan
  spanning every Subscription in a namespace, and if any participant is `Manual` the whole
  plan becomes `Manual`. RHOAI installs `servicemeshoperator3` there with Manual approval, so
  a later `installPlanApproval: Automatic` Subscription in `openshift-operators` silently sits
  in `UpgradePending` forever. Worse, the shared plan bundled a `servicemeshoperator3`
  3.1.0 -> 3.3.6 upgrade, so approving it to unblock Dev Spaces would also have rolled
  `istiod-openshift-gateway` (the cluster's Gateway API ingress). Fix: give an AllNamespaces
  operator its **own namespace + a global OperatorGroup** (`spec: {}`, no targetNamespaces) —
  the pattern `openshift-gitops-operator` uses. `devspaces_mcp_operator_namespace` now
  defaults to `openshift-devspaces-operator` for exactly this reason.
- **The DSC reports Available before KServe can accept a ServingRuntime.** Creating one in
  that window dies on `failed calling webhook "servingruntime.kserve-webhook-server.validator":
  no endpoints available`. A Ready DSC is not sufficient — `roles/model_serving/tasks/main.yml`
  now waits for `endpoints/kserve-webhook-server-service` to have addresses. This aborted a
  whole `site.yml` run at play 1, wasting the operators + GPU work behind it.
- **Reinstalling the NVIDIA driver on a node that already had one** leaves stale
  `/host-dev-char` symlinks; `nvidia-operator-validator`'s `cuda-validation` init container
  then hangs and `ClusterPolicy.status.state` stays `notReady` even though the drivers are
  `2/2 Running` and `nvidia.com/gpu` is allocatable. Deleting the stuck validator pod clears
  it. The role's 20-min budget is enough for a fresh build but tight for a rebuild.

## How RHOAI surfaces OGX (four independent layers)
1. `DataScienceCluster.spec.components.llamastackoperator.managementState: Managed` — the
   toggle. Its `status.components.llamastackoperator.releases[]` is the useful half: it names
   the reconciled versions (e.g. Llama Stack `v0.7.1`, Llama Stack Operator `v0.9.0`) and the
   upstream repos.
2. `llamastackoperators.components.platform.opendatahub.io/default-llamastackoperator` — the
   per-component CR; its Ready condition separates "asked for" from "actually reconciled".
   Backed by `deploy/llama-stack-k8s-operator-controller-manager` in the applications ns.
3. `LlamaStackDistribution` in the user project — the running SERVER. Carries its own pair of
   versions in `.status` (`llamaStackServerVersion: 0.7.2+rhaiv.0`, `operatorVersion: 0.4.0`),
   which do NOT match layer 1's numbers: layer 1 is the platform's pinned releases, layer 3 is
   the running instance.
4. Dashboard: `OdhDashboardConfig.spec.dashboardConfig.genAiStudio: true` plus a **`gen-ai-ui`
   sidecar inside the `rhods-dashboard` pod** (served at `/gen-ai`) — Gen AI Studio is not a
   separate Deployment. It sits alongside `autorag-ui`, `eval-hub-ui`, `maas-ui`, etc.
   Remember the playground filters on the `opendatahub.io/dashboard=true` label ON the LSD, so
   a Ready server without it is invisible and looks exactly like "OGX isn't installed".

## RHOAI 3.5: the DataScienceCluster serves v1 AND v2 (learned the hard way)
- The DSC CRD serves **v1 and v2**, with **v2 as the storage version**. The moment a
  **v2-only component** (`ogx`, `aigateway`, `aipipelines`, `mlflowoperator`, `sparkoperator`,
  `trainer`) is `Managed`, the admission webhook **rejects every v1 write**:
  `cannot modify DataScienceCluster using v1 API: v2-only components are currently Managed: [ogx]`.
  So a cluster with OGX enabled cannot be re-run through the role until the apply follows the
  CRD — `dsc_api_version` is derived from the storage version, exactly like `dsc_valid_components`.
- **v2 dropped `kserve.defaultDeploymentMode` and `kserve.serving`** (3.x is raw-deployment
  only, no Knative); v1 has both. Setting a field the storage version does not define fails
  validation, so the template emits them only when `dsc_kserve_props` contains them.
- The Gen AI playground flag was gated on `'llamastackoperator' in dsc_valid_components` — the
  **pre-3.5** name — so it silently never fired on 3.5, the version that actually ships it.
  Gate on the intersection of both names.

## OGXServer: what the typed spec cannot express (verified live)
- `spec.resources` has **only `models`**, and each model carries only
  name/provider/contextLength/modelType/quantization. There is **no way** to express
  `vector_stores`, `registered_resources.tool_groups`, or a model's `metadata.embedding_dimension`.
- Putting them in `spec.baseConfig` does **not** work: the generator MERGES `providers` but
  **REPLACES `registered_resources.models`** from `spec.resources` alone. Observed live — the
  only embedding model that survived was the provider default `nomic-embed-text-v1.5`, not the
  `granite-embedding-125m-english` the playground BFF hardcodes.
- Net effect on the playground: `POST /v1/vector_stores` fails with
  **`{"error":{"message":"Model 'None' not found."}}`** because `vector_stores` is absent entirely.
- **`spec.overrideConfig` is the only mechanism that could fix it** — a FULL config.yaml,
  mutually exclusive with `providers`, `resources`, `storage`, `disabledAPIs` and `baseConfig`
  (`ogx_use_override_config`, `ogx_override_config.yaml.j2`). Both it and `baseConfig` need the
  ConfigMap labelled `ogx.io/watch: "true"` or the operator's cached client returns NotFound
  while `oc get cm` shows the object.
- **The operator DOES action overrideConfig — but only builds the config volume when it
  CREATES the Deployment.** Patching an existing OGXServer into (or out of) override mode leaves
  the Deployment without its `user-config` volume; the server then falls back to the config baked
  into the distribution image, which is Postgres-backed, and crashloops on
  `RuntimeError: Could not connect to PostgreSQL database server`. **Delete the Deployment** and
  the operator rebuilds it correctly, mounting `user-config`. `ogx_distribution.yml` does this
  automatically, but only when a mode-switch patch actually changed something — note `oc patch`
  prints `patched (no change)` when it did not, so `changed_when` must exclude that or every
  re-run bounces a healthy server.
- The status condition `ConfigGenerated=False, reason=ConfigGenerationInactive,
  "Declarative config generation is not active"` is **informational in override mode** — it means
  "nothing to generate, the config is supplied verbatim", NOT that the field was ignored. Do not
  read it as a failure; check whether the Deployment has the `user-config` volume instead.
- Verified live with overrideConfig: `POST /v1/vector_stores` succeeds
  (`status: completed`) with the granite embedding model, and the vLLM GPU model registers as
  `vllm-inference/<isvc-name>` alongside the remote provider's models.
- `GET /v1/admin/tools` and `GET /v1alpha/admin/connectors` return
  `Internal server error` on this build — `ogx/core/admin.py` does
  `self.deps[Api.tool_groups.value]` and `tool_groups` is a routing-table API with no provider,
  so it is never in `deps`. Adding `tool_groups` to the config's `apis:` does not help. The
  toolgroups themselves still register from the run config; only these admin listings are broken.
- In override mode the operator no longer parses `spec.providers`, so it never wires the
  provider Secrets in — deliver them via `spec.workload.overrides.env[].valueFrom.secretKeyRef`
  (supported), never inline.
- **Switching modes on an EXISTING CR needs the old fields nulled first.** `kubernetes.core.k8s`
  merge-patches, which never deletes keys merely absent from the new definition, so the CR ends
  up with both and the webhook rejects it as mutually exclusive.
- **`POST /v1/toolgroups` is gone** on server 1.1.3+rhaiv.0 — 404. Tool connectors are
  **read-only** (`GET /v1alpha/admin/connectors[/{id}/tools]`, `GET /v1/admin/tools`), so an MCP
  server can only be attached through the run config (`registered_resources.tool_groups`).
  A registration Job that treats 404 as non-fatal exits 0 — report the HTTP result, not the rc,
  or the summary claims a toolgroup that does not exist.
- The `remote::openai` provider **auto-discovers** every model the endpoint offers (56 from
  bedrock-mantle), so `/v1/models` is populated even though only one model is registered.

## Ansible/oc traps that fail silently (all hit live)
- **`ansible.builtin.command` runs the string through `shlex`, which strips inner quotes.** A
  jsonpath filter containing spaces MUST be wrapped in outer single quotes:
  `-o jsonpath='{.items[?(@.spec.displayName=="Red Hat OpenShift AI")].status.phase}'`.
  Without them shlex yields `displayName==Red Hat OpenShift AI` (unquoted) and `oc` dies with
  `unrecognized identifier`; with `failed_when: false` + `until:` that becomes a **10-minute
  silent retry loop** per call site. Same for `{range .items[*]}` — the space splits the argv.
- **`oc get <kind> <name> -A` is rejected**: `a resource cannot be retrieved by name across all
  namespaces`. Use `oc get <kind> -A --field-selector metadata.name=<name>`.
- **A skipped task with `register:` still assigns the variable** — to a skip dict with no `.rc`.
  Re-registering the same name inside a conditional block therefore destroys the outer value and
  later `when: _x.rc != 0` explodes with `'dict object' has no attribute 'rc'` on precisely the
  path where the block was skipped. Register to a distinct name and combine with `| default(1)`.
- **Jinja has no `#` comment syntax.** A YAML comment placed inside a `{{ }}` expression fails
  with `unexpected char '#'`. Keep prose above the task.
- **The serving namespace must be `kind: Namespace`, not `project.openshift.io/v1 Project`.**
  Project is a virtual view over Namespace and its labels are immutable on update, so re-running
  against an existing namespace dies with
  `metadata.labels[modelmesh-enabled]: Invalid value: "false": field is immutable, try updating
  the namespace` — the normal case when `serving_namespace == ogx_namespace`.

## Model serving: the modelcar fallback lies about what it serves
- Only **`modelcar-llama-3-1-8b-instruct-fp8-dynamic`** actually exists under
  `registry.redhat.io/rhelai1/` — the catalog's DeepSeek/Qwen slugs have no modelcar there, so
  `model_storage=modelcar` silently falls back for all of them.
- The fallback used to swap **only the storageUri**, leaving the requested model's
  `tool_parser`. That serves Llama weights with `--tool-call-parser=hermes`, and vLLM then
  returns tool calls as **prose** — OGX, Continue and Lightspeed agent loops all stall with no
  error. `model_effective_parser` now follows the weights actually loaded.
- Prefer serving the model whose modelcar exists under its **true name**: the ISVC name is the
  `--served-model-name` and any OGX `INFERENCE_MODEL` must equal it.

## OGX traces into MLflow (works, but five things must all be right)
- RHOAI's MLflow 3.13 **does** have an OTLP receiver, but it is at the **ROOT** —
  `https://mlflow.<ns>.svc:8443/v1/traces` — NOT under the server's `--static-prefix=/mlflow`.
  Every REST API call IS under `/mlflow`. Posting to `/mlflow/v1/traces` is a 404, which reads
  exactly like "MLflow cannot ingest OTLP" and is the wrong conclusion.
- It is **HTTPS with the OpenShift service CA**. Without
  `OTEL_EXPORTER_OTLP_CERTIFICATE=/var/run/secrets/kubernetes.io/serviceaccount/service-ca.crt`
  the export fails TLS verification (curl without the CA gets `000`) and traces vanish silently.
- It runs `--app-name=kubernetes-auth --enable-workspaces --workspace-store-uri=kubernetes://`,
  so every request needs a bearer token **and** an `x-mlflow-workspace: <namespace>` header —
  workspaces are namespaces. Without it: `400 Workspace context is required for this request`.
- Authorization is a **SelfSubjectAccessReview** (`MLFLOW_K8S_AUTH_AUTHORIZATION_MODE`). The OTLP
  route maps to verb **`update`** on resource **`experiments`** in API group
  **`mlflow.kubeflow.org`** (`auth/rules_base.py`, `OTLP_TRACES_PATH`), with the resource NAME
  parsed from the **`x-mlflow-experiment-id`** header. So the caller needs that RBAC *and* must
  send the experiment id, or it is `403 PERMISSION_DENIED`. The stock `edit` role does NOT
  cover it — grant a Role on `mlflow.kubeflow.org/experiments` instead. Listing workspaces
  succeeds under far weaker rights, so "the SA can see the workspace" proves nothing.
- **Env vars alone give METRICS, not traces.** Spans only exist if the process runs under
  `opentelemetry-instrument`. This distribution image does ship opentelemetry-distro
  (`/opt/app-root/bin/opentelemetry-instrument`), so `workload.overrides.command` reproduces the
  entrypoint's final `exec uvicorn ogx.core.server.server:create_app ...` under the wrapper.
  `/proc/1/cmdline` then shows plain uvicorn — the wrapper execs its target, that is normal.
- `OTEL_EXPORTER_OTLP_HEADERS` is a **static env value**, so it cannot carry the pod's projected
  (rotating) token. A hand-created `kubernetes.io/service-account-token` Secret is still
  populated by the token controller and does not expire; the whole header string (token +
  workspace + experiment id) lives in a Secret so nothing lands in the CR.
- Verified live: three chat calls through OGX produced traces in the `ogx` experiment with real
  latencies and `OK` status, readable at `/mlflow/api/2.0/mlflow/traces?experiment_ids=<id>`
  (note `/api/3.0/.../traces/search` requires a `locations` parameter).

## The dashboard MCP catalog's MariaDB entry is a template, not a deployable server
- Deploying it from the catalog leaves the pod in **CreateContainerConfigError**:
  `secret "mariadb-credentials" not found`. The catalog entry ships literal
  `<DB_USER>` / `<DB_HOST>` / `<DB_NAME>` / `<ALLOWED_HOSTS>` placeholders, references a Secret
  nothing creates, and assumes a MariaDB already exists — there is none on an RHOAI cluster.
  (`rhoai-model-registries/example-db` is the model registry's own MySQL; do not point an
  LLM-driven MCP server at it.) `roles/mcp_examples/tasks/mariadb_example.yml` deploys the
  database, the Secret and a corrected CR.
- The generated CR also lists **`DB_USER` and `DB_PASSWORD` twice** — once as a placeholder
  literal and once as a secretKeyRef. Duplicate env names resolve last-wins so it happens to
  work, but it hides the placeholders. Declare each once.
- **`spec.config.storage[].permissions` defaults to `ReadOnly` for EVERY mount type**, EmptyDir
  included. The MariaDB MCP image opens `/app/logs/mcp_server.log` with a RotatingFileHandler at
  import time and the operator runs it with a read-only root filesystem, so it crashloops on
  `OSError: [Errno 30] Read-only file system`. Mounting an EmptyDir there is not enough — without
  `permissions: ReadWrite` the identical error persists *with a volume visibly attached*, which
  reads as "the mount did not work".
- The SCL MariaDB image (`quay.io/fedora/mariadb-1011`; registry.redhat.io has no rhel9/rhel10
  `mariadb-1011` tag) only reaches **root through the unix socket as the mysql OS user**, so
  `oc exec ... mysql -u root -p"$MYSQL_ROOT_PASSWORD"` fails with
  `ERROR 1045 (28000): Access denied for user 'root'@'localhost'`. Seed as `$MYSQL_USER` over
  `-h 127.0.0.1`; that user already owns `$MYSQL_DATABASE`.

## Ansible splits free-form shell/command strings before running them
- A `#` comment INSIDE an `ansible.builtin.shell: |` block is still parsed by Ansible's argument
  splitter. One unbalanced apostrophe in prose ("this image's root account") aborts the entire
  play at load time with
  `ERROR! failed at splitting arguments, either an unbalanced jinja2 block or quotes`
  — and because the file fails to parse, NO task in it runs, so the cluster looks untouched and
  the error points at the task rather than the comment. Keep prose above the task (the same rule
  as the Jinja `#` trap), or balance every quote inside the block.

## TrustyAI Removed makes the Gen AI playground 500 on EVERY chat call
- Symptom: the playground reports `[http_500] HTTP error! status: 500` when calling a model —
  the model itself is fine. `POST /v1/chat/completions` and `/v1/responses` against OGX both
  return 200, from the route AND from inside `redhat-ods-applications`.
- The BFF (`gen-ai-ui` sidecar) discovers NemoGuardrails CRs BEFORE proxying any chat request and
  treats a missing API group as fatal rather than "no guardrails configured":
  `failed to discover NemoGuardrails service: ... unable to retrieve the complete list of server
  APIs: trustyai.opendatahub.io/v1alpha1: no matches for trustyai.opendatahub.io/v1alpha1`.
  Nothing is broken — with `trustyai: Removed` the group simply does not exist (all APIServices
  are Available). Setting **`trustyai: Managed`** registers
  `nemoguardrails`/`guardrailsorchestrators`/`lmevaljobs`/`trustyaiservices` and the 500 clears.
- Reproduce the BFF directly instead of guessing: it listens on **:8143** inside the dashboard
  pod under `/gen-ai`, and requires the **`x-forwarded-access-token`** header (a bare
  `Authorization:` gets `401 missing required Header`). Going through the dashboard Route instead
  hits the OAuth proxy and returns the HTML login page. Routes worth knowing:
  `/api/v1/lsd/models`, `/api/v1/lsd/responses` (the chat call), `/api/v1/aaa/{vectorstores,mcps,models}`.
- The BFF also logs `failed to get ConfigMap "gen-ai-aa-vector-stores"` / `"gen-ai-aa-mcp-servers"`
  — those are per-project AI-asset ConfigMaps and are NOT the 500: vectorstores returns
  `{"data": []}` and mcps returns 404. Do not chase them.

## NeMo Guardrails in front of a vLLM InferenceService
- Guard the **KServe predictor directly**, not OGX: anything routed through OGX is guarded only
  for callers who go via OGX, while the predictor stays open on its own Service.
- `spec.nemoConfigs[]` takes `{name, configMaps[], default}`. Every file from those ConfigMaps is
  mounted at `/app/config/<name>/`, and the entrypoint demands **three** files there — miss any
  and the container crashloops with a plain message:
  `config.yaml not found` (it is `config.yaml`, NOT `config.yml`), then `rails.co not found`.
  So one ConfigMap must carry `config.yaml` + `prompts.yaml` + `rails.co`.
- Renaming a key does NOT remove the old one — `kubernetes.core.k8s` merge-patches, so
  `config.yml` and `config.yaml` both persisted. Apply the ConfigMap with **`force: true`**
  (replace), and restart the Deployment: the server reads config only at start-up.
- The OpenAI-compatible endpoint **forwards the request's `model` field to the backend**. Sending
  the config id (`model: vllm-guardrails`) makes vLLM answer
  `404 The model 'vllm-guardrails' does not exist`. Send the REAL model name and let
  `default: true` select the config.
- **Prompt shape decides whether the guardrail is usable.** The library looks for a leading
  yes/no, so `prompts.yaml` must end with the canonical
  `Question: Should ... be blocked (Yes or No)?` + `Answer:` form (plus a small `max_tokens`).
  A looser "answer only yes or no" makes a small model reply in prose, which parses as "not no"
  and blocks EVERYTHING — an 8B model refused "What is 2+2?". Verified after the fix: benign
  prompts answer normally, prompt-extraction and credential requests are refused.

## The dashboard MCP catalog needs the MCP Lifecycle Operator
- `mcpCatalog: true` + catalog-source ConfigMaps make the dashboard **list** MCP servers, but
  deploying one from the catalog creates an **`MCPServer`** CR. Without its CRD the UI fails with
  **"MCP server CRD is not available on this cluster"** — the catalog looks perfectly healthy
  right up to the moment you click install.
- The CRD comes from the **MCP Lifecycle Operator** (`openshift/mcp-lifecycle-operator`), which
  is **NOT an OLM operator**: it ships as a single manifest, so it appears in no CatalogSource and
  `oc get packagemanifest` will never find it. Searching all 580 packages on a 3.5 cluster returns
  only Kuadrant's unrelated `mcp-gateway` (`MCPServerRegistration`/`MCPVirtualServer`). Nor is it
  a DSC component — `aigateway: Managed` registers `aigateways.components.platform...` and no MCP
  CRD at all, so enabling it does not help.
- Install it by applying `dist/install.yaml` from a release tag **with no `-n`**: every object
  carries its own `metadata.namespace` (`mcp-lifecycle-operator-system`), and passing one fails
  the whole apply. It brings the Namespace, CRD `mcpservers.mcp.x-k8s.io` (v1alpha1, Namespaced),
  RBAC, Service and controller. The operand image is on `registry.redhat.io`, already covered by
  the cluster pull secret. `roles/mcp_examples/tasks/mcp_lifecycle_operator.yml`.
- An `MCPServer` is declarative — `spec.source.containerImage.ref`, `spec.config.arguments`,
  `spec.config.storage[]` (ConfigMap mounts) and `spec.runtime.security.serviceAccountName`. The
  operator owns the Deployment and Service, so never hand-write them; `status.address` publishes
  the URL and `phase: Running` means reconciled.
- Its `config.toml` has the same trap as the Dev Spaces demo: **`port` is a string**, and the
  server re-reads config only on SIGHUP.
- **The operator-managed server is NOT `--stateless`**, unlike the Dev Spaces one. `tools/list`
  straight after `initialize` is rejected with `method "tools/list" is invalid during session
  initialization`; a client must send `notifications/initialized` and carry the returned
  `Mcp-Session-Id` header. Verified live: 14 tools, zero write tools with `read_only = true`.

## Lightspeed + OGX + the incident MCP (non-obvious)
- **The OGX server's own NetworkPolicy admits only the same namespace,
  `redhat-ods-applications` and the router.** Dev Spaces user namespaces and
  `openshift-lightspeed` are not on that list, so pointing them at OGX yields a silent
  connection timeout. NetworkPolicies are additive, so `allow-ogx-clients`
  (`ogx_client_networkpolicy.yaml.j2`) grants the extra callers without fighting the
  operator-managed policy. Scope its `podSelector` to the OGX pods — never `{}`.
- **Lightspeed's own app-server NetworkPolicy admits only `openshift-console`,
  `openshift-monitoring` Prometheus, and the ingress router.** An ad-hoc probe pod in the same
  namespace cannot reach `:8443` — verify through a Route, not `oc run`.
- On first boot `lightspeed-service-api` builds a Solr RAG index (~3 min) while its liveness
  probe allows only 90s, so the container is killed once and **recovers on restart**. A single
  CrashLoop there is not a misconfiguration.
- Lightspeed 1.1.2 ships its **own** `openshift-mcp-server`, and the model will generally prefer
  it over a registered external one (`server_name: "openshift"` in `tool_calls`).
- The cluster-health (incident) MCP manifests **hardcode `metadata.namespace`**, so they must be
  applied with **no `-n`** — passing one fails the whole apply with
  `the namespace from the provided object "..." does not match the namespace "..."`. The server
  therefore always lands in `coo_namespace` even when COO itself runs elsewhere
  (`coo_operand_namespace`, discovered at run time).
- Its **Deployment and Service have different names**: `cluster-health-analyzer-mcp` vs
  `cluster-health-mcp-server`. Waiting on `deploy/cluster-health-mcp-server` fails against a
  healthy pod and drops the incident MCP from the OLSConfig for no reason.
- COO must get its **own namespace + a global OperatorGroup**, not `openshift-operators` — the
  same shared-InstallPlan trap documented above for Dev Spaces.

## Known Issues / Gotchas
- `oc image info` on a modelcar can fail on auth (not just "missing"); modelcar mode then
  falls back to the guaranteed 8B model — use `model_storage=noobaa` to serve an exact model
  from Hugging Face instead.
- First NVIDIA GPU-operator rollout takes 10–15 min (kernel driver build).
- The DSCInitialization is created minimal + version-safe (`serviceMesh: Removed`) only when
  none exists; an existing DSCI is left untouched.
- `destroy` leaves operators installed unless `-e destroy_operators=true`.
