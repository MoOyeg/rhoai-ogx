#!/usr/bin/env python3
"""
OGX / Llama Stack RAG example — Docling ingestion + inline FAISS.

Verified end-to-end against an OGX server deployed by this project with
`ogx_enable_rag=true` (adds the sentence-transformers embedding model + FAISS +
a default vector store). Docling runs CLIENT-SIDE because the Red Hat OGX image
does not bundle the `docling` package — so run this from a pod/venv that has it:

    pip install docling requests

IMPORTANT (learned live): on the OGX server the models are registered with a
PROVIDER PREFIX. Use the ids exactly as /v1/models reports them, e.g.
  - embedding: sentence-transformers/all-MiniLM-L6-v2   (NOT bare all-MiniLM-L6-v2)
  - LLM:       vllm-inference/<served-model-name>

Point OGX_URL at the OGX external Route (the internal service is behind a
NetworkPolicy). Flow: docling -> chunks -> /v1/embeddings -> /v1/vector-io/insert
(pre-embedded) -> /v1/responses with the file_search tool.
"""
import os
import requests
import urllib3
from docling.document_converter import DocumentConverter
from docling.chunking import HybridChunker

urllib3.disable_warnings()

OGX = os.environ.get("OGX_URL", "https://rhoai-ogx-ogx.apps.<cluster-domain>")
SOURCE = os.environ.get("DOC", "/doc/sample.md")   # PDF/DOCX/HTML/MD/image
EMB = os.environ.get("EMB_MODEL", "sentence-transformers/all-MiniLM-L6-v2")
EMB_DIM = int(os.environ.get("EMB_DIM", "384"))
LLM = os.environ.get("LLM_MODEL", "vllm-inference/meta-llama-3-1-8b-instruct-fp8-dynamic")
QUESTION = os.environ.get("QUESTION", "Summarize the document.")

s = requests.Session()
s.verify = False

# 1) Docling: convert + chunk (structure-aware)
doc = DocumentConverter().convert(SOURCE).document
chunker = HybridChunker()
texts = [chunker.contextualize(chunk=c) for c in chunker.chunk(dl_doc=doc)]
print(f"docling produced {len(texts)} chunks")

# 2) FAISS-backed vector store
vs_id = s.post(f"{OGX}/v1/vector_stores", timeout=60, json={
    "name": "docling_demo", "provider_id": "faiss",
    "embedding_model": EMB, "embedding_dimension": EMB_DIM,
}).json()["id"]
print("vector store:", vs_id)

# 3) Embed the chunks with the OGX embedding model
emb = s.post(f"{OGX}/v1/embeddings", timeout=180,
             json={"model": EMB, "input": texts}).json()["data"]

# 4) Insert pre-embedded chunks into FAISS
chunks = [{
    "content": t, "chunk_id": f"c{i}", "metadata": {"source": SOURCE},
    "chunk_metadata": {"chunk_id": f"c{i}"},
    "embedding": e["embedding"], "embedding_model": EMB, "embedding_dimension": EMB_DIM,
} for i, (t, e) in enumerate(zip(texts, emb))]
r = s.post(f"{OGX}/v1/vector-io/insert", timeout=120,
           json={"vector_store_id": vs_id, "chunks": chunks})
print("insert:", r.status_code)

# 5) RAG query via the Responses API + file_search tool (retrieve + generate)
resp = s.post(f"{OGX}/v1/responses", timeout=180, json={
    "model": LLM, "input": QUESTION,
    "tools": [{"type": "file_search", "vector_store_ids": [vs_id], "max_num_results": 3}],
})
print("rag query:", resp.status_code)
print(resp.json())
