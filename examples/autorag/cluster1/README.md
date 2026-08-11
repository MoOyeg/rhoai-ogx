# AutoRAG on cluster1 (RHOAI 3.4.2) — how this repo wires it

The upstream [AutoRAG example](../readme.md) (Red Hat AI's **Documents RAG Optimization
Pipeline**, IBM ai4rag) runs against a Llama-stack RAG server and produces a leaderboard
of RAG patterns. This folder records how it's wired to **this** project's live stack.

## Prerequisites already provided by this project
| Need (per the upstream tutorial) | Provided by |
|---|---|
| Data-science project + **Pipeline Server** | `ai-examples` project + the `dspa` DataSciencePipelinesApplication |
| **Llama-stack RAG server** (chat + embedding + vector DB) | OGX `rhoai-ogx` in `ai-examples` — embeddings `sentence-transformers/ibm-granite/granite-embedding-125m-english`, LLM `vllm-inference/meta-llama-3-1-8b-instruct-fp8-dynamic`, **inline Milvus** vector DB (added for AutoRAG; see `roles/model_serving/templates/ogx_run_config.yaml.j2`, `ogx_enable_rag: true`) |
| **S3 connections** (data + results) | `aws-connection-example-s3` (Noobaa) |
| **Llama-stack secret** | [`llama-stack-connection.yaml`](llama-stack-connection.yaml) |
| Sample data in S3 | [`upload-sample-data-job.yaml`](upload-sample-data-job.yaml) → `s3://<bucket>/autorag/...` |

## Steps to run (KFP native pipeline path)

```bash
export KUBECONFIG=/path/to/cluster1/kubeconfig
BUCKET=$(oc get secret aws-connection-example-s3 -n ai-examples -o jsonpath='{.data.AWS_S3_BUCKET}' | base64 -d)

# 1. Llama-stack connection + upload the sample data
oc apply -f llama-stack-connection.yaml
oc apply -f upload-sample-data-job.yaml
oc wait --for=condition=complete job/autorag-upload-sample-data -n ai-examples --timeout=180s

# 2. A bearer token for the DSPA API (this kubeconfig is cert-auth => no `oc whoami -t`)
oc create sa autorag-admin -n ai-examples
oc adm policy add-cluster-role-to-user cluster-admin -z autorag-admin -n ai-examples
TOK=$(oc create token autorag-admin -n ai-examples --duration=2h)
RT=$(oc get route ds-pipeline-dspa -n ai-examples -o jsonpath='{.spec.host}')

# 3. Upload the pipeline (use the digest-patched copy — see the IMPORTANT note below)
curl -sk -X POST "https://$RT/apis/v2beta1/pipelines/upload?name=documents-rag-optimization" \
  -H "Authorization: Bearer $TOK" \
  -F "uploadfile=@documents_rag_optimization_pipeline.rhoai342.yaml"

# 4. Create a run (see run params below), then watch:
#    Dashboard -> Data Science Pipelines -> Runs, or the /apis/v2beta1/runs API.
```

### Run parameters (validated shape)
```json
{
  "embeddings_models": ["sentence-transformers/ibm-granite/granite-embedding-125m-english"],
  "generation_models": ["vllm-inference/meta-llama-3-1-8b-instruct-fp8-dynamic"],
  "input_data_bucket_name": "<AWS_S3_BUCKET of aws-connection-example-s3>",
  "input_data_key": "autorag/input_data/",
  "input_data_secret_name": "aws-connection-example-s3",
  "llama_stack_secret_name": "llama-stack-connection",
  "llama_stack_vector_io_provider_id": "milvus",
  "optimization_max_rag_patterns": 2,
  "optimization_metric": "faithfulness",
  "test_data_bucket_name": "<same bucket>",
  "test_data_key": "autorag/benchmark_data.json",
  "test_data_secret_name": "aws-connection-example-s3"
}
```

## IMPORTANT: stale image pin in the dev-branch pipeline
The compiled pipeline on `pipelines-components@rhoai-3.4` pins
`registry.redhat.io/rhoai/odh-autorag-rhel9@sha256:340bd77…`, which is **not published**
in the entitled registry for RHOAI 3.4.2 (`manifest unknown` → `ImagePullBackOff`). The
entitled digest for this cluster is the one the operator advertises:
```bash
oc get deploy rhods-operator -n redhat-ods-operator -o yaml | grep RELATED_IMAGE_ODH_AUTORAG -A1
# -> registry.redhat.io/rhoai/odh-autorag-rhel9@sha256:2f55376c…
```
`documents_rag_optimization_pipeline.rhoai342.yaml` here is the pipeline with that digest
substituted. Re-derive it if your cluster's RHOAI patch level differs.

## Results
When the run completes, open the run's **Artifacts** (Pipelines UI) for the HTML
**leaderboard** and per-pattern artifacts (`pattern.json`, `evaluation_results.json`,
`indexing.ipynb`, `inference.ipynb`). The **AutoRAG UI** (dashboard, left nav under
*Models*) is the alternative front-end for the same pipeline.
