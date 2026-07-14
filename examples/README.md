# RHOAI / OGX examples

Concrete, live-validated examples for the features this project enables. All were
verified on an AWS RHOAI 3.4 cluster (cluster1). Apply them into a data-science
project namespace (one with the `opendatahub.io/dashboard: "true"` label) — the
`ai-examples` project is the shared home for the RAG + pipeline examples.

| Example | File | What it shows |
|---|---|---|
| **Pipeline server** | [`pipeline-server-dspa.yaml`](pipeline-server-dspa.yaml) | A `DataSciencePipelinesApplication` (KFP v2, apiVersion **v1** on RHOAI 3.x). Use **`externalStorage`** (S3/Noobaa), not embedded MinIO — the notebook webhook nil-derefs `objectStorage.externalStorage` when creating an Elyra workbench in the same project. |
| **Kubeflow pipeline** | [`kubeflow-iris-pipeline.yaml`](kubeflow-iris-pipeline.yaml), [`.py`](kubeflow-iris-pipeline.py) | A realistic 4-stage KFP v2 pipeline (load → preprocess → train RandomForest → evaluate) with Dataset/Model/Metrics artifacts. **Ran to Succeeded** on the DSPA. Import via the dashboard, or upload to `POST /apis/v2beta1/pipelines/upload` on the `ds-pipeline-<dspa>` **Route** with a bearer token (the internal API is behind a NetworkPolicy). |
| **Elyra** | [`elyra-hello.pipeline`](elyra-hello.pipeline), [`elyra-hello.py`](elyra-hello.py) | A minimal Elyra generic pipeline + script, opened from a workbench (see below). |
| **S3 connection** | [`s3-connection.yaml`](s3-connection.yaml) | Noobaa `ObjectBucketClaim` + an `aws-connection-*` data connection (scheme'd endpoint). |
| **LLM evaluation** | [`llmeval-sample.yaml`](llmeval-sample.yaml) | A TrustyAI `LMEvalJob` (arc_easy on a tiny HF model; + a served-vLLM variant). Enable via `disableLMEval: false`. |
| **OGX RAG** | [`ogx-rag-docling.py`](ogx-rag-docling.py) | Docling ingestion → sentence-transformers embeddings → inline FAISS → RAG query via the Responses `file_search` tool. |

## Commands

```bash
./ansible-runner.sh features -e 'rhoai_enabled_features=dashboard,workbenches,pipelines,model_serving,trustyai'
./ansible-runner.sh ogx -e ogx_enable_rag=true      # OGX server + RAG providers (docling client-side)
./ansible-runner.sh ai-playground-example           # find a GPU, serve a fitting model, wire the Gen AI playground
./ansible-runner.sh mcp-examples                     # deploy example MCP servers + enable the MCP catalog
```

`pipelines`, `trustyai`, `user_workload_monitoring`, `model_catalog`, `grafana`
are features in the catalog; `ogx_enable_rag` adds the embedding + FAISS providers
to the OGX server.

## Elyra workbench

**Create the workbench from the dashboard, not headlessly.** Two headless gaps on
RHOAI 3.4:
1. The notebook webhook panics unless the project's DSPA uses **externalStorage**
   (nil-deref on `objectStorage.externalStorage`) — so a MinIO-backed DSPA blocks
   it. Use the externalStorage DSPA above.
2. Even then, a CR-created `Notebook` runs (Jupyter/Elyra serve on the pod, pipelines
   submit + run) but **browser access through the `data-science-gateway` returns
   500** — the gateway integration the dashboard sets up (per-user oauth/authz on
   the notebook HTTPRoute) isn't wired by a bare CR.

So: from the **`rh-ai` gateway** dashboard (`https://rh-ai.<apps-domain>/`, the old
`rhods-dashboard-*` route just 301s here) → project → Workbenches → Create
(image "Standard Data Science"). With a DSPA already in the project, RHOAI
auto-wires the Elyra runtime (`ds-pipeline-config`). Then Pipeline Editor → drop
in `elyra-hello.py` → Run against the "Data Science Pipeline" runtime, and view
runs in Data Science Pipelines → Runs.

## Gotchas confirmed live

- **DSPA + Noobaa TLS:** the KFP launcher can't verify Noobaa's service-CA-signed
  S3 cert (`x509: unknown authority`). Use `scheme: http` + port 80 (Noobaa serves
  both), or the `secure: false` externalStorage field.
- **Model ids are provider-prefixed** on OGX (`sentence-transformers/all-MiniLM-L6-v2`,
  `vllm-inference/<model>`) — use them exactly as `/v1/models` reports.
- **NetworkPolicies** guard the DSPA API and the OGX service — reach them via their
  external Routes from arbitrary pods.
- **S3 endpoints** in a data connection need the `https://` scheme (KServe's boto3
  storage-initializer rejects a bare `host:port`).
- **MCP `everything` server:** run the transport's own entrypoint (`node dist/sse.js`),
  not `node dist/index.js sse` (index.js is stdio-only). Give it ~1Gi and no
  liveness probe. The OGX toolgroup REST path (`/v1/toolgroups`) 404s on some OGX
  builds — declare the toolgroup in the run.yaml `tool_groups` instead.
