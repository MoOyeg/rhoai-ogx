# RHOAI / OGX examples

Concrete, live-validated examples for the features this project enables. All were
verified on an AWS RHOAI 3.4 cluster (cluster1). Apply them into a data-science
project namespace (one with the `opendatahub.io/dashboard: "true"` label).

| Example | File | What it shows |
|---|---|---|
| **Pipeline server** | [`pipeline-server-dspa.yaml`](pipeline-server-dspa.yaml) | A `DataSciencePipelinesApplication` (KFP v2, embedded MariaDB + MinIO). apiVersion is **v1** on RHOAI 3.x. |
| **Kubeflow pipeline** | [`kubeflow-hello-pipeline.yaml`](kubeflow-hello-pipeline.yaml) | A compiled KFP v2 "hello-add" pipeline IR. Import via the dashboard (Data Science Pipelines → Import), or upload to `POST /apis/v2beta1/pipelines/upload` on the **`ds-pipeline-<dspa>` Route** with a bearer token (the internal API is behind a NetworkPolicy). |
| **Elyra** | [`elyra-hello.pipeline`](elyra-hello.pipeline), [`elyra-hello.py`](elyra-hello.py) | A minimal 1-node Elyra generic pipeline + its script. See the workbench note below. |
| **S3 connection** | [`s3-connection.yaml`](s3-connection.yaml) | Noobaa `ObjectBucketClaim` + an `aws-connection-*` data connection (scheme'd endpoint). |
| **LLM evaluation** | [`llmeval-sample.yaml`](llmeval-sample.yaml) | A TrustyAI `LMEvalJob` (arc_easy on a tiny HF model; + a served-vLLM variant). Enable via `disableLMEval: false`. |
| **OGX RAG** | [`ogx-rag-docling.py`](ogx-rag-docling.py) | Docling ingestion → sentence-transformers embeddings → inline FAISS → RAG query via the Responses `file_search` tool. |

## Feature toggles (project)

Enable via the `features` flow — e.g.:

```bash
./ansible-runner.sh features -e 'rhoai_enabled_features=dashboard,workbenches,pipelines,model_serving,trustyai'
./ansible-runner.sh ogx -e ogx_enable_rag=true      # OGX server with RAG providers (docling client-side)
```

`pipelines`, `trustyai`, `user_workload_monitoring`, `model_catalog`, `grafana`
are features in the catalog; `ogx_enable_rag` adds the embedding + FAISS providers
to the OGX server (Docling itself runs client-side — the RH OGX image doesn't
bundle the `docling` package).

## Elyra workbench note

Creating the Elyra workbench headlessly via a `Notebook` CR currently trips a
panic in the RHOAI notebook admission webhook on this build. Create the workbench
from the **dashboard** instead (Workbenches → Create, image = "Standard Data
Science"), which auto-wires the Elyra runtime config to the pipeline server when
a DSPA already exists in the project. Then open the Pipeline Editor, drop in
`elyra-hello.py`, and Run against the "Data Science Pipeline" runtime.

## Gotchas confirmed live

- **Model ids are provider-prefixed** on the OGX server (`sentence-transformers/all-MiniLM-L6-v2`,
  `vllm-inference/<model>`) — use them exactly as `/v1/models` reports.
- **NetworkPolicies** guard the DSPA API and the OGX service — reach them via
  their external Routes from arbitrary pods.
- **S3 endpoints** in a data connection need the `https://` scheme (KServe's boto3
  storage-initializer rejects a bare `host:port`).
