# RHOAI / OGX examples

Concrete, live-validated examples for the features this project enables. All were
verified on an AWS RHOAI 3.4 cluster (cluster1) — except
[`devspaces-mcp-demo/`](devspaces-mcp-demo/), which is built from upstream source
and product docs and has not yet been run end-to-end. Apply them into a data-science
project namespace (one with the `opendatahub.io/dashboard: "true"` label) — the
`ai-examples` project is the shared home for the AutoRAG + pipeline examples.

For RAG we use Red Hat AI's **AutoRAG** example (the Documents RAG Optimization
Pipeline) rather than a hand-rolled script — see [`autorag/`](autorag/). The OGX
Llama-stack server in `ai-examples` is the RAG backend it optimizes against.

| Example | File | What it shows |
|---|---|---|
| **Pipeline server** | [`pipeline-server-dspa.yaml`](pipeline-server-dspa.yaml) | A `DataSciencePipelinesApplication` (KFP v2, apiVersion **v1** on RHOAI 3.x). Use **`externalStorage`** (S3/Noobaa), not embedded MinIO — the notebook webhook nil-derefs `objectStorage.externalStorage` when creating an Elyra workbench in the same project. |
| **Kubeflow pipeline** | [`kubeflow-iris-pipeline.yaml`](kubeflow-iris-pipeline.yaml), [`.py`](kubeflow-iris-pipeline.py) | A realistic 4-stage KFP v2 pipeline (load → preprocess → train RandomForest → evaluate) with Dataset/Model/Metrics artifacts. **Ran to Succeeded** on the DSPA. Import via the dashboard, or upload to `POST /apis/v2beta1/pipelines/upload` on the `ds-pipeline-<dspa>` **Route** with a bearer token (the internal API is behind a NetworkPolicy). |
| **Elyra** | [`elyra-workbench.yaml`](elyra-workbench.yaml), [`elyra-hello.pipeline`](elyra-hello.pipeline), [`elyra-hello.py`](elyra-hello.py) | A working Elyra workbench (Notebook CR) + a minimal generic pipeline + script. Opens at the gateway (HTTP 200 verified). |
| **S3 connection** | [`s3-connection.yaml`](s3-connection.yaml) | Noobaa `ObjectBucketClaim` + an `aws-connection-*` data connection (scheme'd endpoint). |
| **LLM evaluation** | [`llmeval-sample.yaml`](llmeval-sample.yaml) | A TrustyAI `LMEvalJob` (arc_easy on a tiny HF model; + a served-vLLM variant). Enable via `disableLMEval: false`. |
| **Dev Spaces + MCP** | [`devspaces-mcp-demo/`](devspaces-mcp-demo/) | **Needs no RHOAI.** [containers/kubernetes-mcp-server](https://github.com/containers/kubernetes-mcp-server) deployed in-cluster (read-only, `cluster-reader`, no Route) and driven from an OpenShift Dev Spaces workspace via the Continue VS Code extension. Ships three deliberately-broken workloads to diagnose. LLM resolves automatically: GPUs → a plain vLLM Deployment (no KServe) → an existing `InferenceService` → any OpenAI-compatible endpoint. Optionally registers the MCP server with OGX and installs OpenShift Lightspeed. |
| **AutoRAG** | [`autorag/`](autorag/) | Red Hat AI's **Documents RAG Optimization Pipeline** (IBM ai4rag) — runs against the OGX Llama-stack RAG server, explores RAG configs and produces a ranked leaderboard + pattern artifacts. Vendored from [red-hat-ai-examples/examples/autorag](https://github.com/red-hat-data-services/red-hat-ai-examples/tree/main/examples/autorag). See [autorag/README.md](autorag/README.md). |

## Commands

```bash
./ansible-runner.sh features -e 'rhoai_enabled_features=dashboard,workbenches,pipelines,model_serving,trustyai'
./ansible-runner.sh ogx                              # OGX Llama-stack RAG server (embeddings + Milvus/FAISS vector DB)
./ansible-runner.sh ai-playground-example           # find a GPU, serve a fitting model, wire the Gen AI playground
./ansible-runner.sh mcp-examples                     # deploy example MCP servers + enable the MCP catalog
./ansible-runner.sh devspaces-mcp                    # NO RHOAI: Kubernetes MCP server + Dev Spaces + Continue
```

`pipelines`, `trustyai`, `user_workload_monitoring`, `model_catalog`, `grafana`
are features in the catalog. The OGX server always registers an embedding model +
vector DB providers, which is the RAG backend the AutoRAG pipeline runs against.

## Elyra workbench (works headlessly — with the right annotation)

A CR-created workbench opens fine on RHOAI 3.4 **if** you set two things right:

1. **DSPA must use `externalStorage`** (not embedded MinIO) — the notebook webhook
   nil-derefs `objectStorage.externalStorage` otherwise (panic).
2. **Annotation `notebooks.opendatahub.io/inject-auth: "true"`** (not the older
   `inject-oauth`). On the RHOAI 3.4 `data-science-gateway` model this injects the
   `kube-rbac-proxy` sidecar (:8443) and makes the odh-notebook controller point
   the notebook's HTTPRoute at that proxy service. **Without it** the controller
   creates a route to :8888 while the Service is :80, so the gateway returns
   `500 cluster_not_found` — that was the "URL can't be opened" symptom.

With both, `elyra-workbench.yaml` above is verified to return **HTTP 200** through
the gateway. Access (after OpenShift login):
`https://rh-ai.<apps-domain>/notebook/<ns>/elyra-workbench/` — the old
`rhods-dashboard-*` route just 301s to the gateway. Because a DSPA already exists
in the project, the webhook auto-wires the Elyra runtime (`ds-pipeline-config`);
open the Pipeline Editor → drop in `elyra-hello.py` → Run against the
"Data Science Pipeline" runtime, and view runs in Data Science Pipelines → Runs.

## Gotchas confirmed live

- **DSPA + Noobaa TLS:** the KFP launcher can't verify Noobaa's service-CA-signed
  S3 cert (`x509: unknown authority`). Use `scheme: http` + port 80 (Noobaa serves
  both), or the `secure: false` externalStorage field.
- **Model ids are provider-prefixed** on OGX (`sentence-transformers/ibm-granite/granite-embedding-125m-english`,
  `vllm-inference/<model>`) — use them exactly as `/v1/models` reports. The embedding
  model matches the Gen AI playground's hardcoded default (768-dim) so its "Create
  vector store" works; a different id yields `Model '<id>' not found`.
- **NetworkPolicies** guard the DSPA API and the OGX service — reach them via their
  external Routes from arbitrary pods.
- **S3 endpoints** in a data connection need the `https://` scheme (KServe's boto3
  storage-initializer rejects a bare `host:port`).
- **MCP `everything` server:** run the transport's own entrypoint (`node dist/sse.js`),
  not `node dist/index.js sse` (index.js is stdio-only). Give it ~1Gi and no
  liveness probe. The OGX toolgroup REST path (`/v1/toolgroups`) 404s on some OGX
  builds — declare the toolgroup in the run.yaml `tool_groups` instead.
