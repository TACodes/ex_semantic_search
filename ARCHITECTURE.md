# ExSemanticSearch - Architecture & Deep Dive

A comprehensive guide to understanding, running, and learning from this Elixir-based semantic search application.

---

## Table of Contents

1. [What This Project Does](#1-what-this-project-does)
2. [Technology Stack](#2-technology-stack)
3. [System Architecture Overview](#3-system-architecture-overview)
4. [Data Flow: Ingestion Pipeline](#4-data-flow-ingestion-pipeline)
5. [Data Flow: Search Pipeline](#5-data-flow-search-pipeline)
6. [Module-by-Module Breakdown](#6-module-by-module-breakdown)
7. [Database Schema & Indexing Strategy](#7-database-schema--indexing-strategy)
8. [The Embedding Model](#8-the-embedding-model)
9. [Embedding Model Alternatives & Recommendations](#9-embedding-model-alternatives--recommendations)
10. [Key Algorithms Explained](#10-key-algorithms-explained)
11. [Infrastructure & Deployment](#11-infrastructure--deployment)
12. [Improvements Made](#12-improvements-made)
13. [Further Improvement Ideas](#13-further-improvement-ideas)
14. [Glossary](#14-glossary)

---

## 1. What This Project Does

ExSemanticSearch is a **web-based semantic search engine** that lets users:

1. **Upload documents** (PDF, TXT, Markdown) or paste raw text
2. **Automatically chunk** documents into overlapping segments
3. **Generate vector embeddings** for each chunk using a transformer model running locally
4. **Store vectors** in PostgreSQL with the pgvector extension
5. **Search** using a **hybrid approach**: combining vector similarity (semantic meaning) with full-text keyword search (exact matches), merged via Reciprocal Rank Fusion

The key insight: traditional keyword search finds exact word matches ("machine learning" finds documents containing those words). Semantic search finds **meaning** ("AI systems that learn from data" would also match documents about machine learning, even without those exact words). This project combines both for best results.

---

## 2. Technology Stack

| Layer | Technology | Purpose |
|-------|-----------|---------|
| **Language** | Elixir 1.17+ | Functional, concurrent, fault-tolerant |
| **Web Framework** | Phoenix 1.8 | HTTP handling, WebSockets, LiveView |
| **Real-time UI** | Phoenix LiveView 1.2 | Server-rendered interactive UI, no JS framework needed |
| **Database** | PostgreSQL 18 | Relational storage + vector operations |
| **Vector Extension** | pgvector | Stores/indexes/queries high-dimensional vectors in Postgres |
| **ML Runtime** | Nx 1.0 + EXLA 1.0 | Numerical computing with hardware acceleration |
| **Model Serving** | Bumblebee 0.8 | Loads HuggingFace transformer models in Elixir |
| **File Extraction** | ExtractousEx 0.2 | Extracts text from PDF/TXT/MD files |
| **CSS** | Tailwind CSS v4 + DaisyUI | Utility-first styling with component library |
| **HTTP Server** | Bandit 1.x | Pure-Elixir HTTP server |

---

## 3. System Architecture Overview

```
                                 +------------------+
                                 |   Browser (UI)   |
                                 |  Phoenix LiveView|
                                 +--------+---------+
                                          |
                                          | WebSocket
                                          |
                                 +--------+---------+
                                 |  SearchLive      |
                                 |  (LiveView)      |
                                 +--------+---------+
                                          |
              +---------------------------+---------------------------+
              |                           |                           |
     +--------+--------+         +--------+--------+         +--------+--------+
     |     Search      |         |      Store      |         |   FileParser    |
     | (hybrid + RRF)  |         |    (ingest)     |         |  (PDF/TXT/MD)   |
     +--+-----------+--+         +--+-----------+--+         +-----------------+
        |           |               |           |
        |           |          +----+-----+     |
        |           |          | Chunker  |     |
        |           |          +----------+     |
        |           v                           v
        |     +-----------+              +-------------+
        |     |   Cache   |              |  PostgreSQL |
        |     |   (ETS)   |              |  + pgvector |
        |     +-----------+              +-------------+
        v
  +-----------+      +------------------------------------+
  |   Embed   +----->|  Nx.Serving x2 (shared bge-small)  |
  | (vectors) |      |  QueryServing / DocumentServing    |
  +-----------+      +------------------------------------+
```

(Search also queries PostgreSQL, and Store also calls Embed; those edges are
omitted for readability.)

**OTP Supervision Tree** (defined in `application.ex`):

```
ExSemanticSearch.Supervisor (one_for_one)
  |-- Telemetry
  |-- Repo (Ecto/PostgreSQL connection pool)
  |-- DNSCluster
  |-- PubSub
  |-- Cache (ETS-based query embedding + search result cache)
  |-- TaskSupervisor (parallel search queries, async ingestion)
  |-- Nx.Serving: ExSemanticSearch.QueryServing    (batch 1, seq 64, no batching delay)
  |-- Nx.Serving: ExSemanticSearch.DocumentServing (batch 32, seq 256, 50 ms window)
  |-- Endpoint (Phoenix HTTP/WebSocket)
```

Both `Nx.Serving` processes are built by `Embed.child_specs/0` from a single loaded copy of the model. The query serving runs each search query immediately, while the document serving groups concurrent ingestion requests into batches of up to 32. Once the tree is up, `Application.start/2` runs a warm-up input through both servings so EXLA's JIT compilation happens at boot, not on the first user request.

---

## 4. Data Flow: Ingestion Pipeline

When a user uploads a document, here is exactly what happens:

```
User uploads PDF  --->  SearchLive.handle_event("ingest", ...)
                              |
                              v
                        FileParser.parse(path, ".pdf")
                        Uses ExtractousEx to extract text
                              |
                              v
                        start_async(:ingest, ...)
                        Runs under TaskSupervisor (non-blocking)
                              |
                              v
                        Store.ingest_document(title, text)
                              |
                    +---------+---------+
                    |                   |
                    v                   |
              Chunker.chunk_with_metadata(text)
              1. Split by markdown headings
              2. Split by paragraphs (\n\n)
              3. Split long segments by sentences
              4. Split by words if still too long
              5. Merge small segments up to chunk_size
              6. Prepend heading to relevant chunks
              7. Apply overlap between chunks
              8. Attach metadata (chunk_index, total_chunks)
                    |                   |
                    v                   |
              Embed.embed_documents!(chunk_texts)
              Sends texts to Nx.Serving in batches of 64
              Each text -> 384-dimensional float vector
              Uses Task.async_stream for concurrency
                    |                   |
                    v                   |
              +-----+------+           |
              | Transaction|           |
              |  INSERT doc|           |
              |  INSERT ALL|  <--------+
              |  chunks    |
              +------------+
                    |
                    v
              handle_async(:ingest, {:ok, {:ok, doc}}, socket)
              LiveView updates UI with new document
```

**Key design decision**: Embedding runs **outside** the database transaction. ML inference is slow (hundreds of ms to seconds), so holding a DB connection during that time would waste connection pool resources.

### Chunking Strategy in Detail

The `Chunker` module (`lib/ex_semantic_search/chunker.ex`) implements a hierarchical splitting strategy:

**Step 1 - Section Splitting**: Text is split at markdown headings (`# H1`, `## H2`, etc.)
```
"## Intro\nText here\n## Methods\nMore text"
  -> [{heading: "## Intro", body: "Text here"}, {heading: "## Methods", body: "More text"}]
```

**Step 2 - Paragraph Splitting**: Each section body is split at double newlines
```
"First paragraph.\n\nSecond paragraph."
  -> ["First paragraph.", "Second paragraph."]
```

**Step 3 - Sentence Splitting**: Paragraphs exceeding `chunk_size` (default: 1000 chars) are split at sentence boundaries (`[.!?]\s+`)

**Step 4 - Word Splitting**: Sentences still too long are split at word boundaries

**Step 5 - Merging**: Small consecutive segments are merged back together up to `chunk_size`

**Step 6 - Heading Prepend**: The section heading is prepended to each chunk for context

**Step 7 - Overlap**: Each chunk (except the first) gets `overlap` characters (default: 200) from the trailing sentences of the previous chunk

**Why overlap?** Without overlap, a concept split across two chunks loses context at the boundary. Overlap ensures continuity.

---

## 5. Data Flow: Search Pipeline

When a user enters a search query:

```
User types query  --->  SearchLive.handle_event("search", ...)
                              |
                              v
                        cancel_async(:search)  <-- drops in-flight search
                        start_async(:search, ...)
                              |
                              v
                        Search.hybrid_search(query)
                              |
                    +---------+---------+
                    |                   |
                    v                   v
            semantic_search()     keyword_search()
            (Task.async)          (Task.async)
                    |                   |
                    v                   v
            Embed query text      PostgreSQL FTS
            Cosine distance       websearch_to_tsquery
            on pgvector HNSW      ts_rank_cd scoring
            Top N results         Top N results
                    |                   |
                    +--------+----------+
                             |
                             v
                    Reciprocal Rank Fusion (RRF)
                    Score = 1/(k+rank_sem) + 1/(k+rank_kw)
                    where k=60
                             |
                             v
                    Deduplicate (max 3 chunks per document)
                             |
                             v
                    Take top `limit` results
                             |
                             v
                    Optionally expand context
                    (fetch neighboring chunks)
                             |
                             v
                    Normalize scores to 0-100%
                             |
                             v
                    handle_async(:search, {:ok, results}, socket)
                    (results of superseded searches are ignored)
                             |
                             v
                    Render results with relevance badges
```

### Why Hybrid Search?

| Search Type | Strengths | Weaknesses |
|------------|-----------|------------|
| **Semantic (vector)** | Finds meaning, synonyms, paraphrases | May miss exact terms, proper nouns |
| **Keyword (FTS)** | Exact matches, proper nouns, acronyms | Misses semantically similar but differently worded text |
| **Hybrid (both)** | Best of both worlds | Slightly more compute |

Example: Searching for "revenue growth" in a financial document:
- Semantic search finds: "sales increased by 15% year-over-year" (meaning match)
- Keyword search finds: "Revenue growth was driven by..." (exact match)
- Hybrid returns both, ranked by combined relevance

---

## 6. Module-by-Module Breakdown

### `ExSemanticSearch.Embed` (`lib/ex_semantic_search/embed.ex`)

**Purpose**: Converts text into 384-dimensional vector representations using asymmetric embedding (queries get a prefix, documents do not).

**How it works**:
- `child_specs/0`: Called once at startup by the application supervisor. Loads the `BAAI/bge-small-en-v1.5` model (pinned to a Hugging Face commit) and tokenizer once, downloading and caching them in `~/.cache/bumblebee/` on first use. Returns two `Nx.Serving` child specs that share the loaded model, both using mean pooling and L2 normalization on EXLA:
  - **QueryServing**: batch size 1, sequence length 64, no batching delay, so a single query runs immediately.
  - **DocumentServing**: batch size 32, sequence length 256, 50 ms batching window for ingestion throughput.
  Each serving's batch size is used both for EXLA compilation and for runtime batching, so the two can't disagree.
- `warm_up!/0`: Runs a dummy input through both servings at startup to trigger EXLA JIT compilation.
- `embed_query!/1`: Embeds a search query by prepending the bge prefix (`"Represent this sentence for searching relevant passages: "`), then checks the ETS cache before running inference. Use this for all search operations.
- `embed_document!/1`: Embeds a single document chunk without any prefix.
- `embed_documents!/2`: Embeds a list of document texts without prefix, using `Task.async_stream` (`max_concurrency: 32`) so concurrent requests fill the DocumentServing's batches. Accepts a `:progress_fn` callback.

**Why L2 normalization?** Normalized vectors make cosine distance equivalent to dot product distance, which is computationally cheaper. It also ensures all vectors have unit length, making similarity scores consistent.

**Why mean pooling?** A transformer produces one vector per token. Mean pooling averages all token vectors into a single sentence vector. This is better than using the [CLS] token alone because it considers all tokens equally.

### `ExSemanticSearch.Chunker` (`lib/ex_semantic_search/chunker.ex`)

**Purpose**: Splits documents into overlapping, semantically coherent chunks.

**Key parameters**:
- `chunk_size`: 1000 characters (roughly 250 tokens for English text)
- `overlap`: 200 characters between consecutive chunks (~2 sentences)

**Why 1000 characters?** Smaller chunks produce more focused results during search - each chunk covers a single topic or data point rather than mixing multiple concepts. At ~4 characters per token, 1000 chars is ~250 tokens, well within the model's 512-token limit. The tradeoff is more chunks per document (longer ingestion), but more precise retrieval.

**Why 200 characters overlap?** 200 chars is roughly 2 sentences, providing good context continuity at chunk boundaries. This prevents concepts that span chunk boundaries from being lost.

**`chunk_with_metadata/2`**: Wraps `chunk/2` and attaches `{chunk_index, total_chunks}` metadata. This metadata enables context expansion (fetching neighboring chunks during search).

### `ExSemanticSearch.Store` (`lib/ex_semantic_search/store.ex`)

**Purpose**: Document lifecycle: ingestion and management.

**Key functions**:
- `ingest_document/3`: Orchestrates the full pipeline (chunk -> embed -> store). Embeds chunks in batches of 64 via `Embed.embed_documents!/2`, retrying a failed batch once. Invalidates the search result cache on success.
- `insert_document_with_chunks/2`: Atomic transaction (`Repo.transact/1`) for document + chunks
- `list_documents/0`: All documents, newest first
- `delete_document/1`: Deletes a document (chunks cascade) and invalidates the search result cache.

### `ExSemanticSearch.Search` (`lib/ex_semantic_search/search.ex`)

**Purpose**: Hybrid semantic + keyword retrieval.

**Key functions**:
- `hybrid_search/2`: Checks the ETS cache first. On a miss, runs semantic and keyword search in parallel, merges them via RRF, then caches the results. Uses `Embed.embed_query!/1` for the query embedding.

**RRF implementation**: See [Key Algorithms](#10-key-algorithms-explained) below. The `k` constant is configured via `config :ex_semantic_search, ExSemanticSearch.Search, rrf_k: 60`.

**Deduplication**: Limits results to max 3 chunks per document to prevent one large document from dominating all results.

**Context expansion**: When enabled, fetches the chunks immediately before and after each result chunk (based on `chunk_index`), providing surrounding context. Uses a batch query to avoid N+1 database queries. Accelerated by a compound functional index on `(document_id, chunk_index)`.

### `ExSemanticSearch.FileParser` (`lib/ex_semantic_search/file_parser.ex`)

**Purpose**: Extracts text content from uploaded files.

Uses the `ExtractousEx` library (Elixir bindings for Apache Tika) to handle PDF, TXT, and MD files. Validates the file extension, checks content against it (the `%PDF` header for PDFs, valid UTF-8 for text), and checks that extracted text is non-empty. `supported_extensions/0` is the single source of truth for accepted uploads. Text longer than `max_text_length` (5M characters by default) is rejected with an error. ExtractousEx would otherwise silently truncate at its own 500k-character default.

### `ExSemanticSearch.Cache` (`lib/ex_semantic_search/cache.ex`)

**Purpose**: ETS-based cache for query embeddings and search results, avoiding redundant ML inference and database queries.

**How it works**: A GenServer creates two ETS tables at startup (`:query_embeddings` and `:search_results`). Tables are `:public` with `read_concurrency: true` so any process (including Task workers) can read/write. Entries have a TTL (30 minutes for embeddings, 25 minutes for search results). Expired entries are lazily removed on read and bulk-cleaned by a periodic sweep every 2 minutes. A max entries cap (10,000 per table) prevents unbounded memory growth.

**Key functions**:
- `get_query_embedding/1` / `put_query_embedding/2`: Cache query text -> embedding vector
- `get_search_results/2` / `put_search_results/3`: Cache (query, opts) -> search results
- `invalidate_results/0`: Clears search results only (called on document ingest/delete)
- `invalidate_all/0`: Clears everything (called during model re-embedding)

### `ExSemanticSearchWeb.SearchLive` (`lib/ex_semantic_search_web/live/search_live.ex`)

**Purpose**: The single-page UI for the entire application.

**Three sections**:
1. **Search**: Form with query input, submit button, and results display
2. **Add Document**: File upload (with progress) or text paste, with auto-title from filename
3. **Documents List**: All ingested documents with delete capability

**Async pattern**: Search and ingestion run via LiveView's `start_async/3` and are handled in `handle_async/3`, so the LiveView process never blocks. The UI shows loading states while operations complete, and ingestion streams throttled `{:ingest_progress, done, total}` messages.

**Race condition protection**: A new search calls `cancel_async(:search)` before `start_async(:search, ...)`. LiveView only delivers the result of the latest task with a given name, so results from superseded searches are discarded.

**Error handling**: `start_async` wraps both raised exceptions and exits (e.g. a `Task.await` timeout) as `{:exit, reason}`, which is shown as a flash message instead of crashing the LiveView.

### Database Schemas

**`ExSemanticSearch.Schemas.Document`** (`lib/ex_semantic_search/schemas/document.ex`):
- `title` (string, required) - Document name
- `source` (string, optional) - Origin/URL
- `meta` (map, optional) - Arbitrary metadata
- `has_many :chunks` - One-to-many relationship

**`ExSemanticSearch.Schemas.Chunk`** (`lib/ex_semantic_search/schemas/chunk.ex`):
- `chunk_text` (string) - The text content of this chunk
- `chunk_meta` (map) - Metadata: `{chunk_index, total_chunks}`
- `embedding` (Pgvector.Ecto.Vector) - 384-dimensional float vector
- `belongs_to :document` - Foreign key with cascade delete
- `searchable_text` (tsvector, generated) - PostgreSQL full-text search column

---

## 7. Database Schema & Indexing Strategy

### Tables

```sql
-- Documents table
CREATE TABLE documents (
  id BIGINT PRIMARY KEY,
  title VARCHAR(255) NOT NULL,
  source VARCHAR,
  meta JSONB,
  inserted_at TIMESTAMP,
  updated_at TIMESTAMP
);

-- Chunks table
CREATE TABLE chunks (
  id BIGINT PRIMARY KEY,
  document_id BIGINT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
  chunk_text TEXT NOT NULL,
  chunk_meta JSONB,              -- {"chunk_index": 0, "total_chunks": 5}
  embedding VECTOR(384) NOT NULL, -- pgvector column
  searchable_text TSVECTOR       -- generated from chunk_text
    GENERATED ALWAYS AS (to_tsvector('english', coalesce(chunk_text, ''))) STORED,
  inserted_at TIMESTAMP,
  updated_at TIMESTAMP
);
```

### Indexes

| Index | Type | Column | Purpose |
|-------|------|--------|---------|
| `chunks_document_id_index` | B-tree | `document_id` | Fast lookups by parent document |
| `chunks_embedding_index` | **HNSW** | `embedding` | Approximate nearest neighbor search |
| `chunks_searchable_text_idx` | **GIN** | `searchable_text` | Full-text search |
| `chunks_document_id_chunk_index_idx` | B-tree (functional) | `(document_id, (chunk_meta->>'chunk_index')::int)` | Fast neighbor chunk fetching during context expansion |
| `documents_inserted_at_desc_idx` | B-tree | `(inserted_at DESC, id DESC)` | Newest-first document listing |

### Why HNSW over IVFFlat?

The project started with IVFFlat and migrated to HNSW (Hierarchical Navigable Small World). Here is why:

| Property | IVFFlat | HNSW |
|----------|---------|------|
| **Build time** | Faster | Slower |
| **Query speed** | Fast | Faster |
| **Recall accuracy** | Good (depends on `lists` param) | Better (consistently high) |
| **Requires training** | Yes (needs data to build lists) | No |
| **Insert performance** | Must rebuild periodically | Incremental inserts |
| **Memory** | Lower | Higher |

HNSW is better for this use case because:
1. No need to tune `lists` parameter or rebuild the index
2. Better recall (finds more truly relevant results)
3. Supports incremental inserts (new documents indexed immediately)

### The Generated tsvector Column

```sql
searchable_text TSVECTOR GENERATED ALWAYS AS (to_tsvector('english', coalesce(chunk_text, ''))) STORED
```

This is a **stored generated column**: PostgreSQL automatically computes and stores the tsvector representation whenever `chunk_text` changes. Benefits:
- No application-level code needed to maintain it
- Automatically uses English stemming (e.g., "running" -> "run")
- Removes stop words ("the", "is", "at")
- GIN index makes full-text queries fast

---

## 8. The Embedding Model

### Current Model: `BAAI/bge-small-en-v1.5`

| Property | Value |
|----------|-------|
| Architecture | BERT (12 layers, 12 attention heads) |
| Parameters | 33.4 million |
| Output dimensions | 384 |
| Max sequence length | 512 tokens |
| MTEB Average | ~62.2/100 |
| MTEB Retrieval | ~51.7/100 |
| License | MIT |

**Previous model**: `sentence-transformers/all-MiniLM-L6-v2` (22.7M params, MTEB Avg 56.3, Retrieval 41.9). Upgraded for +23% better retrieval quality with the same 384 dimensions (no database migration needed).

### Asymmetric Embedding (Query Prefix)

bge-small-en-v1.5 uses **asymmetric embedding**: queries and documents are embedded differently for optimal retrieval.

- **Query embedding** (`embed_query!/1`): Prepends the prefix `"Represent this sentence for searching relevant passages: "` before embedding. This tells the model the text is a search query.
- **Document embedding** (`embed_document!/1`, `embed_documents!/1`): No prefix. Documents are embedded as-is.

This asymmetry improves retrieval because the model learns that queries and documents have different intent patterns.

### How the Model Generates Embeddings

1. **Tokenization**: Text is split into subword tokens using a WordPiece tokenizer (e.g., "unhappiness" -> ["un", "##happiness"])
2. **Token embedding**: Each token is mapped to a learned 384-dimensional vector
3. **Transformer layers**: 12 BERT layers apply self-attention, where each token's representation is updated based on its relationship to every other token
4. **Mean pooling**: All token vectors are averaged into a single 384-dimensional sentence vector
5. **L2 normalization**: The vector is normalized to unit length (L2 norm = 1.0)

The result is a point in 384-dimensional space where semantically similar texts cluster together.

### Model Caching

On first startup, Bumblebee downloads the model from HuggingFace Hub (~134MB) and caches it in `~/.cache/bumblebee/huggingface/`. The model is pinned to a specific commit in `config/config.exs`, so a new upload to the Hub can't silently change the embeddings. Subsequent startups load from the local cache. This is Bumblebee's default behavior - it stores downloaded model weights, tokenizer configs, and generation configs in this directory to avoid re-downloading.

### Re-embedding After Model Change

When changing embedding models, all existing chunks must be re-embedded because different models produce incompatible vector spaces. Use:

```bash
mix reembed
```

This task re-embeds every chunk with `embed_documents!/2` (32 concurrent requests feeding the document serving), writes the new embeddings back in transactions of 100 rows, and invalidates the ETS cache.

### Why Cosine Distance?

Cosine distance measures the angle between two vectors, ignoring magnitude. With L2-normalized vectors, cosine distance = 1 - dot product. This means:
- Distance 0.0 = identical meaning
- Distance 1.0 = orthogonal (unrelated)
- Distance 2.0 = opposite meaning

---

## 9. Embedding Model Alternatives & Recommendations

### Comparison Table

| Model | Params | Dims | Max Tokens | MTEB Avg | MTEB Retrieval | Bumblebee Compatible |
|-------|--------|------|------------|----------|----------------|---------------------|
| all-MiniLM-L6-v2 (previous) | 22.7M | 384 | 256 | 56.3 | 41.9 | Yes (confirmed) |
| **BAAI/bge-small-en-v1.5** (current) | 33.4M | 384 | 512 | 62.2 | 51.7 | Yes (confirmed) |
| **snowflake-arctic-embed-s** | 33.4M | 384 | 512 | N/A | 52.0 | Yes (BERT-based) |
| intfloat/e5-small-v2 | 33.4M | 384 | 512 | 59.9 | 49.0 | Yes (BERT-based) |
| all-mpnet-base-v2 | 109M | 768 | 384 | 57.8 | 43.8 | Yes (MPNet) |
| **BAAI/bge-base-en-v1.5** | 109M | 768 | 512 | 63.6 | 53.3 | Yes (BERT-based) |
| **snowflake-arctic-embed-m** | 109M | 768 | 512 | N/A | 54.9 | Yes (BERT-based) |
| nomic-ai/nomic-embed-text-v1.5 | 137M | 768 | 8192 | 62.3 | 53.3 | Yes (confirmed) |

### Potential Further Upgrades

**If you can change to 768 dimensions**: `snowflake-arctic-embed-m` offers the best retrieval performance (54.9 MTEB retrieval), but requires a database migration to change the vector column from 384 to 768 dimensions.

**If you have long documents**: `nomic-ai/nomic-embed-text-v1.5` supports 8192 tokens - 16x more than the current model. This could allow larger chunk sizes and fewer chunks per document.

### What Upgrading Requires

1. Change `model_repo` (and `query_prefix`, which is model-specific) under `ExSemanticSearch.Embed` in `config/config.exs`
2. (If dimensions change) Create a migration to alter the vector column from 384 to new dimension
3. Re-embed all existing documents with `mix reembed` (embeddings are not cross-compatible between models)
4. (If model uses prefixes) Update `@query_prefix` in `embed.ex`

---

## 10. Key Algorithms Explained

### Reciprocal Rank Fusion (RRF)

RRF merges ranked results from multiple search methods. For each result, its RRF score is:

```
RRF_score = SUM over each ranker: 1 / (k + rank_i)
```

Where `k` is a constant (60 in this project) and `rank_i` is the result's position in ranker `i` (1-indexed).

**Example**:
- Document A: semantic rank 1, keyword rank 5
  - Score = 1/(60+1) + 1/(60+5) = 0.01639 + 0.01538 = 0.03177
- Document B: semantic rank 3, keyword rank 1
  - Score = 1/(60+3) + 1/(60+1) = 0.01587 + 0.01639 = 0.03226
- Document C: semantic rank 2, not in keyword results
  - Score = 1/(60+2) + 0 = 0.01613

Result order: B (0.0323) > A (0.0318) > C (0.0161)

**Why k=60?** This is the standard value from the original RRF paper. It dampens the impact of high ranks, preventing a single #1 ranking from dominating. Higher k values make rankings more uniform; lower k values give more weight to top positions.

### HNSW (Hierarchical Navigable Small World)

The HNSW index enables approximate nearest neighbor search in O(log n) time instead of O(n) brute-force scanning.

**How it works**: Imagine a layered graph. The top layer has few nodes with long-range connections (highways). Lower layers have more nodes with shorter connections (local roads). To find a query's nearest neighbor:

1. Start at the top layer's entry point
2. Greedily walk to the node closest to the query
3. Drop to the next layer and repeat
4. At the bottom layer, the node you reach is approximately the nearest neighbor

This is why it's called "navigable small world" - like the six degrees of separation phenomenon, any node can be reached quickly through the hierarchy.

### Cosine Distance with pgvector

pgvector computes cosine distance as:

```
cosine_distance(a, b) = 1 - (a . b) / (||a|| * ||b||)
```

With L2-normalized vectors (||a|| = ||b|| = 1), this simplifies to:

```
cosine_distance(a, b) = 1 - a . b
```

pgvector uses the `<=>` operator for cosine distance and the `vector_cosine_ops` operator class for indexing.

---

## 11. Infrastructure & Deployment

### Docker Setup

```yaml
# docker-compose.yml
services:
  db:
    image: pgvector/pgvector:pg18    # PostgreSQL 18 with pgvector pre-installed
    environment:
      POSTGRES_USER: ex_semantic_search
      POSTGRES_PASSWORD: ex_semantic_search_dev   # local development only
      POSTGRES_DB: ex_semantic_search_dev
    ports:
      - "127.0.0.1:5432:5432"
    volumes:
      - pgdata:/var/lib/postgresql
```

### Running Locally

```bash
# 1. Start PostgreSQL with pgvector
make start

# 2. Install dependencies and set up database
mix setup

# 3. Start the Phoenix server
mix phx.server

# 4. Visit http://localhost:4000
```

On first startup, `Nx.Serving` downloads the `BAAI/bge-small-en-v1.5` embedding model from HuggingFace (~134MB). This is cached in `~/.cache/bumblebee/huggingface/` for subsequent starts.

### Production Configuration

Production reads from environment variables:
- `DATABASE_URL` - PostgreSQL connection string
- `SECRET_KEY_BASE` - Phoenix session signing key
- `PHX_HOST` - Public hostname
- `PORT` - HTTP port (default 4000)
- `PHX_SERVER=true` - Enable HTTP server in releases

---

## 12. Improvements Made

The following improvements were applied to the codebase:

### 12.1 Race Condition Fix in Search (search_live.ex)

**Problem**: If a user submits a new search before the previous one completes, both async tasks race to send results. The UI could display results from the wrong (older) query.

**Solution**: Searches run via `start_async(:search, ...)`; a new search cancels the in-flight one with `cancel_async/2`, and LiveView ignores results from superseded tasks.

### 12.2 Error Handling in Async Tasks (search_live.ex)

**Problem**: If embedding or database operations fail inside `Task.start/1`, the error is swallowed. The UI would show the loading spinner indefinitely.

**Solution**: Both tasks run via `start_async/3`, which reports raised errors *and* exits to `handle_async/3` as `{:exit, reason}`. They are displayed to the user via flash notifications.

### 12.3 Batch Neighbor Chunk Fetching (search.ex)

**Problem**: Context expansion performed one database query per result (N+1 queries). With 10 results, that is 10 separate queries.

**Solution**: All `(document_id, chunk_index)` pairs for neighboring chunks are collected in a single pass and fetched with one batch query using dynamic Ecto conditions. Results are stored in a map for O(1) lookup.

### 12.4 Transaction Error Handling (store.ex)

**Problem**: `insert_document_with_chunks/2` used `{:ok, doc} =` pattern match inside the transaction. If the insert failed (e.g., missing title), it would crash with a `MatchError` instead of returning a clean `{:error, changeset}`.

**Solution**: The transaction now uses `Repo.transact/1` with a `with` expression, so a failed insert rolls back and returns a clean `{:error, changeset}` tuple.

### 12.5 Embedding Model Upgrade to bge-small-en-v1.5 (embed.ex, store.ex)

**Problem**: The original `all-MiniLM-L6-v2` model (22.7M params) had relatively low retrieval quality (MTEB Retrieval score 41.9/100).

**Solution**: Upgraded to `BAAI/bge-small-en-v1.5` (33.4M params, MTEB Retrieval 51.7/100) - a +23% improvement in retrieval quality with the same 384 dimensions, requiring no database migration. Implemented asymmetric embedding: `embed_query!/1` adds the bge query prefix, `embed_document!/1` and `embed_documents!/1` embed without prefix. Added `mix reembed` task for re-embedding existing data after model changes.

### 12.6 Compound Index for Neighbor Chunk Fetching (migration)

**Problem**: The `fetch_neighbor_chunks_batch` function queries `WHERE document_id = X AND (chunk_meta->>'chunk_index')::int = Y`. PostgreSQL could only use the B-tree index on `document_id`, then had to sequentially scan JSONB for each matching row.

**Solution**: Added a compound functional index `chunks_document_id_chunk_index_idx` on `(document_id, ((chunk_meta->>'chunk_index')::int))`. PostgreSQL now uses an efficient index scan for both conditions.

### 12.7 ETS-based Search Result Caching (cache.ex, search.ex, embed.ex)

**Problem**: Repeated searches for the same query recomputed the embedding (slow ML inference) and re-ran database queries every time.

**Solution**: Added `ExSemanticSearch.Cache` GenServer with two ETS tables: `:query_embeddings` (30-min TTL) and `:search_results` (25-min TTL). Query embeddings are cached in `embed_query!/1`. Full search results are cached in `hybrid_search/2`. Cache is invalidated when documents are ingested or deleted. Periodic sweep every 2 minutes removes expired entries. Max 10,000 entries per table prevents unbounded memory growth.

### 12.8 Silent Truncation of Large Files (file_parser.ex)

**Problem**: ExtractousEx caps extracted text at 500,000 characters by default, so larger documents (e.g. the Meta 10-K PDF) were silently cut off, even though the app's limit is 5M characters.

**Solution**: `FileParser` asks ExtractousEx for `max_text_length + 1` characters and rejects anything longer with a clear error. Parsing now also runs inside the async ingest task, so a large PDF no longer blocks the LiveView process.

### 12.9 Sentence Splitting Fixes (chunker.ex)

**Problem**: The abbreviation guard in the sentence regex looked for `Dr`, `Mr`, … immediately before the whitespace, but at that point the text ends in `Dr.`, so the guard never applied and "Dr. Smith" was split. Re-merged sentences were also joined with blank lines (`"\n\n"`) instead of spaces.

**Solution**: The lookbehind now includes the period, the lookahead also recognizes typographic opening quotes, and sentences are re-joined with a single space.

### 12.10 Shared Model and Consistent Batching (embed.ex)

**Problem**: The query and document servings each loaded the model separately, and the document serving's EXLA compile batch size (hard-coded 32) was configured separately from its runtime batch size, so changing one could break the other.

**Solution**: `Embed.child_specs/0` loads the model once for both servings and derives compile and runtime batch sizes from the same config value. The model is pinned to a Hugging Face commit for reproducible embeddings.

---

## 13. Further Improvement Ideas

### High Impact

1. **Cross-encoder reranking** - Re-score the top ~20 hybrid results with a cross-encoder (e.g. `BAAI/bge-reranker-base`). This is usually a bigger quality gain than switching to a larger embedding model, and needs no re-embedding.

2. **Authentication** - The app has no user accounts; anyone who can reach it can add and delete documents. Add auth (e.g. `mix phx.gen.auth`) before any public deployment.

3. **Add pagination** to search results. Currently limited to 10 results with no "load more" capability

### Medium Impact

4. **Add document source tracking** - populate the existing `source` field during ingestion (filename, URL, etc.)

5. **Weighted RRF** - Allow configurable weights for semantic vs. keyword search instead of equal 1:1 weighting

### Lower Impact

6. **Rate limiting** on search and ingestion to prevent abuse

7. **Full-text search on document metadata** (title, source) in addition to chunk text

8. **Configurable chunk_size and overlap** in the UI or per-document

---

## 14. Glossary

| Term | Definition |
|------|-----------|
| **Embedding** | A fixed-size vector (list of floats) that represents the semantic meaning of text. Similar texts have similar embeddings. |
| **Vector** | A point in high-dimensional space. In this project, 384 dimensions. |
| **Cosine distance** | A measure of angle between two vectors. 0 = identical direction, 1 = perpendicular, 2 = opposite. |
| **pgvector** | A PostgreSQL extension that adds vector data types, operators, and indexing. |
| **HNSW** | Hierarchical Navigable Small World - a graph-based index for fast approximate nearest neighbor search. |
| **IVFFlat** | Inverted File Flat - an older index type that partitions vectors into lists for faster scanning. |
| **Transformer** | A neural network architecture using self-attention. Powers models like BERT, GPT, etc. |
| **BERT** | Bidirectional Encoder Representations from Transformers - the architecture used by the embedding model. |
| **Tokenizer** | Converts text to integer token IDs that the model can process. Uses WordPiece subword splitting. |
| **Mean pooling** | Averaging all token embeddings to produce a single sentence embedding. |
| **L2 normalization** | Scaling a vector to unit length (L2 norm = 1). Required for cosine similarity to work correctly. |
| **RRF** | Reciprocal Rank Fusion - a technique for combining ranked results from multiple search methods. |
| **FTS** | Full-Text Search - PostgreSQL's built-in keyword search using tsvector/tsquery. |
| **tsvector** | PostgreSQL type storing a sorted list of lexemes (word stems) for full-text search. |
| **GIN index** | Generalized Inverted Index - PostgreSQL index type optimized for full-text search. |
| **Chunk** | A segment of a larger document, sized to fit within the embedding model's token limit. |
| **Overlap** | Shared text between consecutive chunks, preventing context loss at chunk boundaries. |
| **Nx** | Numerical Elixir - Elixir library for multi-dimensional arrays and numerical computing. |
| **EXLA** | Elixir XLA - Compiler backend for Nx that uses Google's XLA for hardware-accelerated computation. |
| **Bumblebee** | Elixir library for running pre-trained HuggingFace transformer models via Nx. |
| **Nx.Serving** | OTP process that manages batched ML inference, automatically grouping concurrent requests. |
| **LiveView** | Phoenix library for building real-time, server-rendered interactive UIs over WebSockets. |
| **ETS** | Erlang Term Storage - in-memory key-value store built into the BEAM VM, used here for caching query embeddings and search results. |
| **MTEB** | Massive Text Embedding Benchmark - standardized evaluation of embedding model quality across 56+ tasks. |
