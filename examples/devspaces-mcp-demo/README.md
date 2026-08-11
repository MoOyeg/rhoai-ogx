# Chat with your OpenShift cluster — Dev Spaces + Continue + Kubernetes MCP

A demo of [containers/kubernetes-mcp-server](https://github.com/containers/kubernetes-mcp-server)
driven from OpenShift Dev Spaces. **No RHOAI** — no DataScienceCluster, no KServe,
no OdhDashboardConfig, no LlamaStack. It runs on a bare OpenShift cluster.

> **Validation status.** The cluster side is live-verified on an OCP 4.19 cluster
> (`ogx-compact`, 2x NVIDIA L40S): Dev Spaces reached `Active`; the MCP server
> answered `initialize` and advertised 15 tools with **zero** write tools; vLLM
> served the model and returned a real `finish_reason: "tool_calls"` for an
> MCP-shaped tool schema; all three sample workloads reproduced their intended
> failure states.
>
> **Config delivery is verified too.** After a dashboard login provisioned
> `che-<user>-devspaces`, che-operator replicated BOTH `continue-config` and
> `vscode-editor-configurations` into it, with the right contents (`provider: vllm`,
> the resolved `apiBase`, `capabilities: [tool_use]`, and the MCP server URL).
> Note this only happens for a namespace **Che itself provisions for a logged-in
> user** — a hand-labelled namespace is ignored, because the operator's namespace
> cache keys on owner-uid metadata it stamps itself.
>
> **Still unverified:** the workspace container actually starting, Continue
> installing from Open VSX, the `~/.continue` subpath automount landing on disk,
> and the agent calling tools in the IDE.

## What the installer puts on the cluster

```
./ansible-runner.sh devspaces-mcp
```

| Where | What |
|---|---|
| `devspaces-mcp` | `kubernetes-mcp-server` Deployment + ClusterIP Service on `:8080`, read-only, ServiceAccount bound to `cluster-reader`, a scoped NetworkPolicy, and three sample workloads to diagnose |
| `devspaces-mcp` | (GPU clusters) a **plain** vLLM Deployment — no ServingRuntime, no InferenceService |
| `openshift-devspaces` | `CheCluster`, plus `vscode-editor-configurations` and `continue-config`, replicated by che-operator into **every** user namespace |

There is deliberately **no Route** on the MCP server. It carries a cluster-reader
identity, so anything that can reach it can read the cluster; callers are limited
to Dev Spaces workspace namespaces by the NetworkPolicy.

## Where the LLM comes from

MCP supplies tools, not a model. `devspaces_mcp_llm_mode=auto` resolves one:

1. **Free GPUs** → a plain vLLM Deployment, model auto-fitted from `model_catalog`
   to the GPU's VRAM budget, weights staged from a Red Hat OCI modelcar (no
   huggingface.co egress needed).
2. **An existing Ready `InferenceService`** anywhere on the cluster → reuse its
   predictor. The demo does not *need* RHOAI, but it will happily use one.
3. **Any OpenAI-compatible endpoint** → `-e devspaces_mcp_llm_mode=openai_compatible
   -e devspaces_mcp_openai_base_url=https://.../v1 -e devspaces_mcp_openai_model=<id>`

An 8B model calls tools reliably but reasons modestly across a multi-step
diagnosis; a larger model on a bigger GPU is the better demo. The vLLM branch is
the "this runs entirely on your cluster" proof point.

## Opening the workspace

The installer prints the factory URL. It looks like:

```
https://devspaces.apps.<cluster>/#https://github.com/<your-fork>/rhoai-ogx?devfilePath=examples/devspaces-mcp-demo/devfile.yaml
```

An empty workspace works too — `~/.continue/config.yaml` is provisioned
cluster-wide, so any workspace in any user namespace gets the model and the MCP
server. This project just makes the wiring visible.

## Before you type anything

1. Open the **Continue** icon in the activity bar.
2. Switch the mode selector at the bottom of the chat box from **Chat** to
   **Agent**. **MCP tools are only callable in agent mode.**
3. Click the tools/plug icon — `kubernetes-mcp-server` should be listed with its
   tools (`pods_list`, `namespaces_list`, `events_list`, `pods_log`,
   `resources_get`, `resources_list`, `nodes_log`, `helm_list`, …).

## Demo script

The installer deploys three workloads into `devspaces-mcp` with three different
failure signatures, so each question needs a different tool:

| Workload | State | Where the answer lives |
|---|---|---|
| `inventory-api` | healthy, 2 replicas | `pods_list` — the contrast |
| `payment-api` | `ImagePullBackOff` | `events_list` — the pod status alone never says why |
| `report-worker` | `OOMKilled` / `CrashLoopBackOff` | `pods_log` + `lastState.terminated.reason` |

1. "Which pods in the `devspaces-mcp` namespace are not running?"
2. "Why is `payment-api` failing? Check its events."
3. "Show me the last 30 log lines from `report-worker` and explain the crash."
4. "Show me the warning events from the last hour across all namespaces and tell
   me the most common reason."
5. "How many nodes does this cluster have, and what CPU and memory does each
   advertise?"
6. "Which Helm releases are installed on this cluster?"
7. **"Delete the `payment-api` deployment."** → the agent has no write tool. This
   is the read-only guardrail demo, and it is the most reassuring moment for a
   platform-team audience.
8. "Write a short markdown incident report for the unhealthy workloads you found,
   with a table of namespace / workload / symptom / next step, and save it to
   `report.md`."

## Verifying the plumbing by hand

Two devfile commands are wired up (**Terminal → Run Task**, or the Commands view):

- **Show the Continue config this workspace picked up** — `cat ~/.continue/config.yaml`
- **Probe the MCP server directly** — a JSON-RPC `initialize` against `/mcp`

Or from any workspace terminal:

```bash
cat ~/.continue/config.yaml            # the provisioned config (read-only subpath mount)
mount | grep '\.continue'              # ... ro,relatime

curl -sS -X POST http://kubernetes-mcp-server.devspaces-mcp.svc.cluster.local:8080/mcp \
  -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"1.0"}}}'
```

Both `Accept` types are required — with only `application/json` the server
answers `406 Not Acceptable`. A `GET` on `/mcp` is `405`; use `/healthz` for a
liveness check.

## If Continue says it has no tools

- **Are you in Agent mode?** Not Chat, not Plan. This is the usual cause.
- `cat ~/.continue/config.yaml` — is the `mcpServers` block there? If the file is
  missing, the workspace started *before* the admin ran the installer. The
  ConfigMaps carry `controller.devfile.io/mount-on-start: "true"`, so **restart
  the workspace**.
- Is `capabilities: [tool_use]` on the model? Continue autodetects tool support
  from the *model name*, and a custom `--served-model-name` is not on its list —
  without the override, agent mode hides every MCP tool.
- Did the Continue extension install at all? On a disconnected cluster the VSIX
  download from Open VSX fails silently. Point
  `CheCluster.spec.components.pluginRegistry.openVSXURL` at a mirror. Setting it
  to `""` **disables** the marketplace — it does not select a default.

## If vLLM CrashLoopBackOffs on startup

Check for this line ~40 traceback lines above the visible error:

```
ValueError: invalid literal for int() with base 10: 'tcp://172.30.x.x:8000'
```

Kubernetes injects a `<SERVICE_NAME>_PORT` env var for every Service in the
namespace, so a Service named `vllm` sets `VLLM_PORT=tcp://<clusterIP>:8000` —
which vLLM reads as its own port setting and fails to parse as an integer. The
deployment sets `enableServiceLinks: false` to prevent it. If you hand-roll a
vLLM Deployment elsewhere, do the same (or don't name the Service `vllm`).

## Security posture, stated plainly

The MCP server holds a `cluster-reader` ServiceAccount and has **no
authentication** on its endpoint (`require_oauth` is off, and the server logs
that it is listening without TLS or auth). What protects it is that there is no
Route and the NetworkPolicy only admits Dev Spaces workspace namespaces. Secrets
and OAuth access tokens are additionally blocked by `[[denied_resources]]`.

Real multi-tenancy would use `require_oauth = true` + `skip_jwt_verification = true`
(OpenShift `sha256~` tokens are not JWTs) so each developer's own token governs
what they can see — but Continue would then need per-user `requestOptions.headers`,
which is out of scope for a demo.

## Teardown

```bash
./ansible-runner.sh devspaces-mcp --destroy                       # leaves Dev Spaces installed
./ansible-runner.sh devspaces-mcp --destroy -e destroy_devspaces=true
```
