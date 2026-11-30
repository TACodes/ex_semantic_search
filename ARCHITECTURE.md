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
DocumentServing          embedding, batch 16, lengths 128-512 in steps of 64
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

- **Pages**: Tika wraps each PDF page in `<div class="page">`; every block records its page. Text outside the pages is dropped: Tika puts the PDF's bookmark outline there, which used to be indexed as a list of titles on the last page.
- **Headings**: `<h1>`–`<h6>` from Word heading styles, OpenDocument and HTML. "Headings" that are only numbering (`1.`, `(a)`, as in legislation HTML) are folded into the paragraph they number, so they don't replace the real section title.
- **Numbered headings in documents without heading markup** (`FileParser.Headings`): PDFs and plain text keep their structure only as numbered lines ("6 Term and Termination", "Item 1A. Risk Factors", "ARTICLE XII Governing Law", "Appendix A — …", "A.2 Length") or as run-in headings that start a paragraph, as most contracts have ("7 Indemnification and Insurance. 7.1 Each Party will …", split into a heading and its text). Every document is laid out differently, so these become headings only where the structure is clear, because a wrong heading does more harm than a missing one:
  - the line is short, starts with a section number and reads like a title (most longer words capitalised), so "1. Supplier shall deliver the goods" stays text; a run-in title has at most 8 words and ends at the first full stop that isn't part of an abbreviation ("U.S.");
  - it has a few lines of its own text (80+ characters), or is the parent of a sub-section that does. This leaves tables of contents, indexes, chart labels and "Item 1B … None." as text, and stops a wrong heading cutting a section into fragments;
  - the document's section numbers, in reading order, mostly follow one sequence: each greater than the one before (`4` < `4.1` < `4.2` < `5`, Roman numerals by value, lettered appendices after all numbers), or starting again at `1`/`I`, as exhibits and schedules do. At least three lines and 75% of the candidates must fit; otherwise the document gets no inferred headings at all (the Fed report's chart labels, for example).

  Measured on the evaluation set, inferred headings raised MRR@10 for technical documents from 42.7 to 52.3 and for reports from 71.7 to 82.2, and kept unanswerable questions from looking like strong matches. `config :ex_semantic_search, ExSemanticSearch.FileParser.Headings, enabled: false` turns them off.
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

`Embed` loads the model once and runs two `Nx.Serving` processes on it: a query serving (batch 1, no batching delay) and a document serving (batch 16). Each is compiled for several input lengths (documents: 128 to 512 tokens in steps of 64) and pads a batch to the smallest that fits its longest input, so a 100-token chunk doesn't pay for 512.

**Ingestion speed**: embedding is ~95% of ingestion time (parsing the 171-page Meta 10-K takes 2.4 s, chunking 0.4 s). `Embed.embed_documents!/2` sorts a document's chunks by token count and sends them as whole batches, two in flight, then restores their order. It used to send chunks one by one; the serving groups requests by padded length, so each group of mixed-length chunks ran as several partial batches, each costing as much as a full one. Measured on the Meta 10-K (541 chunks, Ryzen 7 7735U, AC power): 69.6 s → 25.0 s, with the same vectors (cosine ≥ 0.9999997 to the old ones, i.e. float rounding) and unchanged eval results. Batch 16 is as fast as 32 and wastes less on short documents; 64 is slower. Splitting the CPU into two XLA devices running batches in parallel gained another 12%, not enough to justify the extra environment setting.

**Model**: `BAAI/bge-small-en-v1.5` (384 dimensions), pinned to a Hugging Face commit. Chosen by comparing candidates on the evaluation set (see [§12](#12-design-decisions-and-their-evidence)).

**Pooling**: mean pooling over the token outputs, L2-normalized, so cosine similarity equals the dot product. The model card recommends the `[CLS]` token instead (`1_Pooling/config.json`: `pooling_mode_cls_token: true`), but on the evaluation set mean pooling scored better, both for vector search alone (MRR@10 51.2 vs 48.0) and for the full pipeline (67.6 vs 66.5). The setting is `Embed.pooling`; changing it requires `mix search.reindex`.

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
             (queries using "phrases", upper-case OR, -exclude are taken literally;
              a lower-case "or" in a question is an ordinary word)
   ↓
weighted Reciprocal Rank Fusion  →  top 20
   ↓
cross-encoder rerank: score (query, heading + passage) pairs, sort by score
   ↓
optional cap on chunks per document (off by default; never when searching one document)
   ↓
results with score, probability = sigmoid(score), label strong/possible/weak
```

The two retrievals run in parallel. Results are cached per query and filters (ETS, 25 minutes) and the cache is cleared whenever a document changes.

**Why hybrid?** Vector search understands paraphrase but blurs exact identifiers; keyword search is exact but misses paraphrase. RRF combines the two rankings without needing comparable scores:

```
score(chunk) = w_semantic / (k + rank_semantic) + w_keyword / (k + rank_keyword),  k = 60
```

**Why "any word" keyword matching?** `websearch_to_tsquery` requires every word; a natural question ("how much notice is needed if we don't want the contract to roll over") almost never has all its words in one passage, so keyword search returned nothing and contributed nothing. Chunks matching all words still rank first.

**Why rerank?** Both retrievers compare separately computed representations. A cross-encoder reads question and passage together, which is far more accurate, but too slow for a whole library — so it re-scores only the top 20 (`bge-reranker-base` takes about 0.2 s per passage on a 16-core CPU). Its score also gives an absolute relevance signal, which RRF can't: the labels and the "No strong match" warning come from it.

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

Useful switches: `--keep` reuses the ingested documents between runs, `--fresh --keep` re-ingests (needed after a parser, chunker or embedding change), `--set key=value` overrides a search setting, `--reranker REPO` tries another cross-encoder, `--no-infer-headings` ingests without numbered-heading inference, and `--out FILE` writes the report with every question's rank, so two runs can be compared question by question.

**Held-out check.** `test/data/eval/heldout.json` holds questions written after the settings were chosen, from passages sampled at random (two per document), and never used for tuning. Run it with `mix search.eval --keep --questions test/data/eval/heldout.json` to check that a result on the main set isn't an artefact of tuning on it. With 15 questions per type, one question moves a type's score by about 7 points, so small differences are noise.

---

## 12. Design decisions and their evidence

Every setting below was chosen with `mix search.eval` on the bundled set (60 questions, four document types), accepting a change only if it raised the overall score without making a type worse. Numbers are Hit@1 / Hit@5 / Hit@10 / MRR@10 overall unless noted; one question moves a type's score by about 7 points, so differences of one question are treated as noise.

| Decision | Evidence |
|---|---|
| **Original version** (baseline) | 33.3 / 60.0 / 60.0 / 44.0, ~0.1 s per search |
| No per-document cap on results | Hit@10 68 → 85: capping at 3 chunks per document pushed right answers out of the top 10 |
| **Reranker `BAAI/bge-reranker-base`**, 20 candidates | 51.7 / 81.7 / 86.7 / 63.6, every type above baseline, ~4.5 s per search. `ms-marco-MiniLM-L6-v2`: 41.7 / 73.3 / 85.0 / 56.0 at ~1.1 s. The larger `bge-reranker-v2-m3`: MRR 66.3 vs 68.2, 15 s per search, same misses |
| 20 rerank candidates (not 30 or 40) | 30: MRR +0.2 but reports −5.4 and 50% slower; 40: no better, and an unanswerable question rose to p = 0.19 |
| Reranker score alone decides the order | Blending it with the first-stage (RRF) rank, any weight tried: MRR ≤ 68.1 vs 68.2 |
| Reranker sees section heading + passage, not the document title | With the title: MRR +2.0 overall, but legal −6.5 (GDPR recitals overtook the binding articles) |
| Document embedding: sorted, whole batches of 16, 64-token length steps | Ingestion of the 9 eval documents 333.6 s → 110.6 s (5.8 → 17.4 chunks/s); identical vectors and eval results |
| **Embedding `bge-small-en-v1.5`** | `bge-base-en-v1.5` and `snowflake-arctic-embed-m-v1.5` were not better and embed 3× slower |
| **Mean pooling** | Vector search alone: MRR 51.2 vs 48.0 for `[CLS]`; full pipeline 67.6 vs 66.5 |
| **Numbered-heading inference** on | Technical MRR 42.7 → 52.3, reports 71.7 → 82.2, research 69.7 → 61.7 (two borderline questions, both papers' headings correct); overall 64.3 → 66.5; without it an unanswerable question scored p = 0.98 |
| Run-in headings ("7 Indemnification and Insurance. 7.1 …") | Scores within noise (one Fed report question 1 → 2, another 4 → 3; MRR 71.3 → 70.6); the supply agreement's sections 3–5, 7, 8, 11, 13–16 and 18–20 get their own headings instead of inheriting the previous one ("insurance" clauses were labelled "6 Term and Termination") |
| Lower-case "or" is a word, not search syntax | A question containing "or" required every other word to match: legal MRR 75.6 → 82.2, one miss → rank 1 |
| Match labels: Strong ≥ 0.5, Possible ≥ 0.1 | Top result of the 10 unanswerable questions (main and held-out): max p = 0.06, so they are always *Weak*; correct top answers: median 0.79, 10th percentile 0.08 |
| **Current version** | 58.3 / 86.7 / 90.0 / 70.6 (56.7 / 83.3 / 88.3 / 68.6 with the original answer phrases, comparable to the baseline row); held-out set (measured before run-in headings): 50.0 / 83.3 / 94.4 / 62.4; 4.2 s per search |

**Where the remaining misses come from** (`search.eval --out` plus a per-question trace of every stage): most are questions in everyday words for something the document says in its own terms ("roll over" / *renew*). Even the single sentence holding the answer gets a reranker probability near 0 for them, with either reranker; asked in the document's terms, all were found at rank 1–2. The rest sit just outside the 20 reranked candidates. Two answer phrases in the set were wrong and are corrected: the UK GDPR as amended in 2025 moved the one-month response deadline from Article 12 to Article 12A, and NIST's Appendix A.3 also answers the password-composition question.


---

## 13. Limits and possible next steps

- **English only.** The embedding model, reranker and full-text configuration are English. Other languages need a multilingual embedding model (e.g. multilingual-e5), a multilingual reranker and the `simple` text-search configuration.
- **Single user, local.** No authentication; one node (startup recovery assumes no other node runs jobs).
- **Tables and charts** in PDFs are extracted as text in reading order; numbers in complex tables can lose their row/column context.
- **OCR** is slow (several seconds per page) and only as good as the scan.
- **GPU**: EXLA can use CUDA (`XLA_TARGET=cuda12`), which would make larger embedding models and rerankers practical.
