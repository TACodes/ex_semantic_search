# ExSemanticSearch — Architecture

## Contents

1. [What it does](#1-what-it-does)
2. [System overview](#2-system-overview)
3. [Ingestion pipeline](#3-ingestion-pipeline)
4. [Parsing](#4-parsing)
5. [Chunking](#5-chunking)
6. [Embedding](#6-embedding)
7. [Search pipeline](#7-search-pipeline)
8. [Database schema](#8-database-schema)
9. [Background jobs and recovery](#9-background-jobs-and-recovery)
10. [Interface](#10-interface)
11. [Measuring quality](#11-measuring-quality)
12. [Design decisions and their evidence](#12-design-decisions-and-their-evidence)
13. [Limits and possible next steps](#13-limits-and-possible-next-steps)

---

## 1. What it does

ExSemanticSearch indexes a personal library of documents and finds the passages that answer a question. It combines:

- **vector search**, which matches meaning ("ending the contract early" finds "either party may terminate"),
- **keyword search**, which matches exact terms, names and numbers ("S256", "86,482"),
- **a cross-encoder reranker**, which reads the question and each candidate passage together and decides which really answers it.

Results are passages of the user's own documents with their page and section, never generated text. Everything, including the ML models, runs locally.

---

## 2. System overview

```
 Browser ──LiveView──> SearchLive ──> Search ──┬─> Embed (query serving) ──> pgvector HNSW
                                               ├─> PostgreSQL full-text (GIN)
                                               └─> Rerank (cross-encoder serving)
         ──LiveView──> LibraryLive ──> Store ──> Storage (original files)
                                         │
                                         └─> Oban job ──> IngestWorker ──> Store.process
                                                             FileParser → Chunker → Embed → chunks
         ──HTTP──────> DocumentFileController ──> Storage (open/download originals)
```

**Supervision tree** (`application.ex`), in start order:

```
Telemetry, Repo, DNSCluster, PubSub, Cache (ETS), TaskSupervisor
Recovery :reset          resets jobs/documents interrupted by a crash, before Oban starts
QueryServing             embedding, batch 1, lengths 64/256
DocumentServing          embedding, batch 32, lengths 128/256/384/512
RerankServing            cross-encoder, batch 8, lengths 256/512
Oban                     queue :ingest, concurrency 1
Recovery :enqueue        queues documents that are waiting for (re)indexing
Endpoint
```

Oban starts after the model servings so no job runs before the models are loaded. After the tree is up, every compiled input length of each serving is run once, so EXLA's JIT compilation happens at boot rather than on the first request.

---

## 3. Ingestion pipeline

```
upload / paste / mix search.ingest
  │
  ├─ FileParser.validate        extension + file signature (magic bytes)
  ├─ duplicate check            SHA-256 of the content; unique index on documents.sha256
  ├─ Storage.put_file           original kept under <root>/<sha[0..1]>/<sha>.<ext>
  ├─ insert document            status "queued"
  └─ IngestWorker job ───────►  Store.process:
                                  status "processing"
                                  FileParser.parse      → blocks (headings, paragraphs, pages)
                                  Chunker.chunk_blocks  → chunks within the token budget
                                  Embed.embed_documents → vectors, in batches of 64 with one retry
                                  one transaction: delete old chunks, insert new, status "ready"
```

- Validation and storage happen while the user waits (milliseconds), so a wrong file type is reported immediately; parsing and embedding happen in the job.
- Progress (`{:ingest_progress, id, done, total}`) and status changes are broadcast on the `"documents"` PubSub topic; the library page updates live.
- Replacing chunks in one transaction means a re-indexed document is always searchable, either in its old or its new form.
- A file that can't be read or contains no text fails permanently with a message for the user; other errors are retried (3 attempts).

---

## 4. Parsing

`FileParser` returns a list of **blocks** — `%{type: :heading | :text, text, level, page}` — plus page count and metadata.

| Format | How |
|--------|-----|
| PDF, DOCX, DOC, ODT, RTF, PPTX, HTML | ExtractousEx (Apache Tika) with `xml: true`; the XHTML is walked by `FileParser.Xhtml` (LazyHTML) |
| TXT, Markdown | `FileParser.Markdown`: `#` headings and blank-line paragraphs, read directly |

What the XHTML walk keeps and fixes:

- **Pages**: Tika wraps each PDF page in `<div class="page">`; every block records its page.
- **Headings**: `<h1>`–`<h6>` from Word heading styles, OpenDocument and HTML. "Headings" that are only numbering (`1.`, `(a)`, as in legislation HTML) are folded into the paragraph they number, so they don't replace the real section title.
- **Tables**: one block per row, cells joined by `|`.
- **Running headers, footers and margin notes**: short lines repeated on at least 30% of a PDF's pages are removed, as are page numbers at page edges.
- **Hyphenation**: words split across line breaks (`inter-\nnational`) are joined; soft hyphens and control characters are dropped.

**OCR**: when `tesseract` is on the PATH, PDFs are extracted with Tika's `ocr_strategy: "AUTO"`, which OCRs pages without a usable text layer. Without it, a PDF with no text fails with a message explaining how to install Tesseract.

**Word comments workaround**: the Tika build bundled with ExtractousEx cannot load the schema for Word comments, so *any* DOCX with review comments fails ("TIKA-198 … OOXMLParser"). `FileParser.Docx.strip_comments/1` removes the comment parts, their relationships and the comment markers before extraction; the document text is unchanged.

---

## 5. Chunking

`Chunker.chunk_blocks/2`:

1. **Sections**: headings split the document into sections, each with a heading path such as `CHAPTER IV › Article 33 Notification of a personal data breach` (last three levels).
2. **Units**: each paragraph within the target size is one unit; longer paragraphs are split at sentence boundaries (an abbreviation-aware regex: "Dr. Smith", "U.S.", "e.g."), and run-on text without punctuation at word boundaries.
3. **Packing**: units are packed greedily up to `target_tokens` (300); a small last chunk is merged into the previous one.
4. **Overlap**: each later chunk in a section starts with the last sentences (up to `overlap_tokens`, 45) of the previous one. Overlap never crosses a section boundary.
5. **Context header**: what gets embedded is `"<document title> — <heading path>\n<chunk text>"`; the stored and displayed text is the chunk alone.
6. **Hard limit**: the embedded text is measured with the model's own tokenizer (`Embed.count_tokens/1`, Rust `tokenizers`, no truncation) and must fit `max_tokens` (510 = 512 minus the two special tokens). Anything longer is shortened (overlap dropped, then split), so the model never silently ignores the end of a chunk.

Each chunk records `chunk_index`, `heading`, `page_start` and `page_end` (pages of its own text, not the overlap).

---

## 6. Embedding

`Embed` loads the model once and runs two `Nx.Serving` processes on it: a query serving (batch 1, no batching delay) and a document serving (batch 32, 50 ms batching window). Each is compiled for several input lengths and pads every input to the smallest that fits, so a 100-token chunk doesn't pay for 512.

**Model**: `BAAI/bge-small-en-v1.5` (384 dimensions), pinned to a Hugging Face commit. Chosen by comparing candidates on the evaluation set (see [§12](#12-design-decisions-and-their-evidence)).

**Pooling**: BGE models are trained to use the final hidden state of the `[CLS]` token as the sentence vector (see the model's `1_Pooling/config.json`: `pooling_mode_cls_token: true`). The servings use `output_pool: :cls_token_pooling` and L2-normalize, so cosine similarity equals the dot product. (An earlier version used mean pooling, which doesn't match how the model was trained.)

**Asymmetric prefixes**: queries get the instruction `Represent this sentence for searching relevant passages: `; documents get none. Query embeddings are cached (ETS, 30 minutes).

---

## 7. Search pipeline

`Search.search/2`:

```
query ──┬─ vector search:  embed query → ORDER BY cosine distance (HNSW) LIMIT 60
        │    SET LOCAL hnsw.ef_search = 200 (HNSW returns at most ef_search rows)
        │    SET LOCAL hnsw.iterative_scan = relaxed_order when filtering
        └─ keyword search: chunks matching ANY query word, those matching ALL first,
             ranked by ts_rank_cd / ts_rank, LIMIT 60
             (queries using "phrases", or, -exclude are taken literally)
   ↓
weighted Reciprocal Rank Fusion  →  top 30
   ↓
cross-encoder rerank: score (query, heading + passage) pairs, sort by score
   ↓
at most 3 chunks per document (no limit when searching one document)
   ↓
results with score, probability = sigmoid(score), label strong/possible/weak
```

The two retrievals run in parallel. Results are cached per query and filters (ETS, 25 minutes) and the cache is cleared whenever a document changes.

**Why hybrid?** Vector search understands paraphrase but blurs exact identifiers; keyword search is exact but misses paraphrase. RRF combines the two rankings without needing comparable scores:

```
score(chunk) = w_semantic / (k + rank_semantic) + w_keyword / (k + rank_keyword),  k = 60
```

**Why "any word" keyword matching?** `websearch_to_tsquery` requires every word; a natural question ("how much notice is needed if we don't want the contract to roll over") almost never has all its words in one passage, so keyword search returned nothing and contributed nothing. Chunks matching all words still rank first.

**Why rerank?** Both retrievers compare separately computed representations. A cross-encoder reads question and passage together, which is far more accurate, but too slow for a whole library — so it re-scores only the top 30. Its score also gives an absolute relevance signal, which RRF can't: the labels and the "No strong match" warning come from it.

**Highlighting**: `Search.highlight/2` runs PostgreSQL `ts_headline` with the query's words (stemmed, so "renewal" marks "renews"), using control characters as markers. The LiveView escapes all document text and adds only its own `<mark>`/`<br>` tags.

---

## 8. Database schema

```sql
documents
  id, title, source ("upload" | "paste" | "import"), meta (jsonb: author, created, …)
  filename, content_type, byte_size, sha256 UNIQUE, storage_key
  page_count, status, error, chunk_count, tags text[] (GIN), indexed_at, timestamps

chunks
  id, document_id → documents ON DELETE CASCADE
  chunk_index, heading, page_start, page_end, token_count, chunk_text, chunk_meta
  embedding vector(384)            -- HNSW index, vector_cosine_ops
  searchable_text tsvector GENERATED ALWAYS AS
    (to_tsvector('english', coalesce(heading,'') || ' ' || chunk_text)) STORED   -- GIN index
  INDEX (document_id, chunk_index)  -- neighbouring chunks for "show surrounding text"

oban_jobs, …                        -- background jobs
```

**HNSW vs IVFFlat**: HNSW needs no training step, handles inserts without re-clustering, and has better recall at the same speed; its cost is build time and memory, which are small at the scale of a personal library.

**Upgrading older installs**: migration 004 marks existing documents `needs_reindex`; they stay searchable and are re-embedded in the background. Documents from before original files were kept are re-embedded from their stored chunk text.

---

## 9. Background jobs and recovery

- `IngestWorker` (Oban, queue `ingest`, concurrency 1 — embedding already uses every core) processes one document per job; jobs are unique per document while waiting.
- On boot, `Recovery` makes jobs left "executing" by a crash runnable again and resets documents left "processing" (single-node assumption), then queues every document that is waiting. `Oban.Plugins.Lifeline` is a second safety net; `Pruner` deletes finished jobs after 7 days.
- Mix tasks (`search.ingest`, `search.reindex`, `search.eval`, `benchmark`) start the app with job processing and recovery disabled, so running one beside the server never takes over or resets the server's jobs.

---

## 10. Interface

- **`/` — SearchLive**: query and filters are URL parameters (`?q=…&docs=1,2&tag=…`), so searches are bookmarkable and the back button works. Search runs in `start_async`; a newer search cancels an older one. Ten results are shown at a time from up to thirty.
- **`/documents` — LibraryLive**: multi-file upload, paste, live status and progress (rate-limited), inline rename and tags, re-index, delete, filtering.
- **`/documents/:id/file` — DocumentFileController**: PDFs and plain text open in the browser (so `#page=N` links work) with `Content-Security-Policy: sandbox`; HTML and Office files are always downloaded. Stored HTML is never rendered in the app's origin.

---

## 11. Measuring quality

`mix search.eval` (runs in the test environment):

1. ingests the documents listed in the question file through the real pipeline,
2. asks every question; a result is correct if it comes from the expected document and contains one of the answer phrases (compared ignoring case, spacing and punctuation, so PDF hyphenation and ligatures don't matter),
3. reports Hit@1/5/10 and MRR@10 per document type and overall, search latency (cold cache), ingestion speed, chunk sizes against the token limit, and the reranker probabilities of correct top results vs. unanswerable questions (used to set the label thresholds),
4. warns about answer phrases that no single chunk contains (a data or chunking problem, not a search miss).

The bundled set covers four document types (legal, technical, reports, research) so that no setting is tuned for one kind of document. A change is accepted only if it improves the overall score without making any type worse.

---

## 12. Design decisions and their evidence

<!-- EVAL-EVIDENCE -->

---

## 13. Limits and possible next steps

- **English only.** The embedding model, reranker and full-text configuration are English. Other languages need a multilingual embedding model (e.g. multilingual-e5), a multilingual reranker and the `simple` text-search configuration.
- **Single user, local.** No authentication; one node (startup recovery assumes no other node runs jobs).
- **Tables and charts** in PDFs are extracted as text in reading order; numbers in complex tables can lose their row/column context.
- **OCR** is slow (several seconds per page) and only as good as the scan.
- **GPU**: EXLA can use CUDA (`XLA_TARGET=cuda12`), which would make larger embedding models and rerankers practical.
