# ExSemanticSearch

[![CI](https://github.com/TACodes/ex_semantic_search/actions/workflows/ci.yml/badge.svg)](https://github.com/TACodes/ex_semantic_search/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A private, local search engine for your documents, built with Elixir, Phoenix LiveView and PostgreSQL + pgvector.

Add contracts, reports, manuals or papers (PDF, Word, OpenDocument, RTF, PowerPoint, HTML, text, Markdown — scanned PDFs too), then search them by *meaning*: ask a question and get the passages that answer it, with the page they're on and a link to the original. Everything runs on your machine; no document text leaves it.

It finds passages; it does not write answers (it is not a RAG / chatbot app), so every result is your documents' own text.

## Features

- **Hybrid retrieval**: vector similarity (pgvector HNSW) and PostgreSQL full-text search, merged with Reciprocal Rank Fusion
- **Reranking**: a cross-encoder re-scores the top candidates and labels each result as a *strong*, *possible* or *weak* match; when nothing matches well, the page says so
- **Sources you can check**: each result shows the document, page(s) and section heading, with an *Open at page* link to the original file
- **Structure-aware chunking**: chunks follow headings, paragraphs and sentences, are sized in model tokens (so nothing is cut off before embedding), and never overlap across sections
- **Many formats**: PDF (with OCR for scanned pages), DOCX, DOC, ODT, RTF, PPTX, HTML, TXT, Markdown
- **Background ingestion**: uploads are queued as jobs (Oban) and keep going if you close the tab or restart the app; progress shows live
- **Library management**: upload up to 20 files at once, paste text, tag, rename, re-index, delete; duplicate files are detected
- **Filters**: search within selected documents or tags; searches live in the URL, so they can be bookmarked
- **Measurable quality**: `mix search.eval` scores search against questions with known answers, per document type
- **Local ML**: embedding and reranking models run on your CPU (or GPU) via Nx/EXLA

## Tech Stack

| Layer | Technology |
|-------|------------|
| Language | Elixir 1.17+ / OTP 26+ |
| Web | Phoenix 1.8, LiveView 1.2 |
| Database | PostgreSQL 18 + pgvector |
| Jobs | Oban |
| ML runtime | Nx, EXLA, Bumblebee |
| Embedding model | BAAI/bge-small-en-v1.5 (English) |
| Reranker | BAAI/bge-reranker-base |
| Parsing | ExtractousEx (Apache Tika), Tesseract OCR |

## Prerequisites

- **Elixir** >= 1.17 and **Erlang/OTP** >= 26
- **Docker & Docker Compose** for PostgreSQL with pgvector (or your own server, see below)
- **C compiler** (`gcc` or `clang`), required by EXLA
- **Tesseract** (optional, for scanned PDFs): `sudo apt install tesseract-ocr` (macOS: `brew install tesseract`). Without it, PDFs that have no text layer are rejected with a message saying so.

## Getting Started

```bash
git clone https://github.com/TACodes/ex_semantic_search.git
cd ex_semantic_search

make start        # PostgreSQL + pgvector in Docker (waits until healthy)
mix setup         # dependencies, database, assets
mix phx.server
```

Open [localhost:4000](http://localhost:4000), go to **Library** and add documents.

On first start the models (~220 MB) are downloaded from Hugging Face into `~/.cache/bumblebee`. After that the app works offline; set `BUMBLEBEE_OFFLINE=true` to make sure it never tries to download.

### Using an existing PostgreSQL server

Any PostgreSQL server with [pgvector](https://github.com/pgvector/pgvector) 0.8+ works. The dev and test configs expect this role; it must be a superuser because the migration runs `CREATE EXTENSION vector`:

```sql
CREATE ROLE ex_semantic_search WITH LOGIN SUPERUSER PASSWORD 'ex_semantic_search_dev';
```

These credentials are for local development only.

## Usage

### Adding documents

- **Library → Add files**: pick up to 20 files (100 MB each), optionally with tags, and press *Add*. Files are stored and indexed in the background; the table shows progress, and any failure with its reason.
- **Library → Paste text**: for text that isn't in a file. Markdown headings (`# Title`) are recognised.
- **Whole folders**: `mix search.ingest ~/Documents/contracts --tags "contracts"` imports every supported file in a folder (recursively), skipping files already in the library.

Original files are kept in `~/.local/share/ex_semantic_search/files` (set `STORAGE_DIR` to change it), so results can link to them and documents can be re-indexed.

### Searching

Type a question or description and press Enter. Each result shows:

- the document, page(s) and section heading, and an **Open at page** / **Download original** link
- the passage, with your search words highlighted
- a **Strong / Possible / Weak match** label from the reranker
- **Show surrounding text** for the passages just before and after

Search syntax also works for exact needs: `"exact phrase"`, `OR` (upper case; a lower-case "or" in a question is just a word), and `-exclude`.

Use the **Documents** and **tag** filters to search within part of your library.

### Mix tasks

| Command | Description |
|---------|-------------|
| `mix search.ingest PATH [--tags "a, b"]` | Import a file or a folder of files |
| `mix search.reindex [--all \| --id N]` | Rebuild documents from their original files (after changing models or chunk settings) |
| `mix search.eval [--questions FILE]` | Measure search quality on questions with known answers (see below) |
| `mix benchmark` | Time ingestion and search on the sample 10-K filings |

`search.eval` and `benchmark` run in the test environment and never touch your library.

### Make targets

| Command | Description |
|---------|-------------|
| `make start` / `make stop` | Start or stop PostgreSQL |
| `make backup` | Back up the database and original files to `backups/` |
| `make restore STAMP=…` | Restore a backup (stop the server first) |
| `make db-reset` | Drop, recreate, migrate and seed the dev database |
| `make server` / `make test` | Start the server / run the tests |
| `make docker-clean` | Remove the containers and volume (**deletes DB data**) |

Back up regularly: the database holds the index and the storage folder holds your originals.

## Search quality

`mix search.eval` ingests a set of documents, asks questions whose answers are known, and reports how often the right passage is the top result (Hit@1), in the top 5 / 10, and the MRR@10, per document type and overall, plus search latency.

The question set (`test/data/eval/questions.json`; the documents themselves are third-party and must be downloaded first, see [`test/data/SOURCES.md`](test/data/SOURCES.md)) has 60 questions over contracts and law (a supply agreement, GDPR), technical documents (NIST SP 800-63B, RFC 9700), reports (two 10-Ks, a Federal Reserve report) and research papers, plus 8 questions with no answer, used to calibrate the match labels.

Results on a 16-core CPU without GPU, default settings (Hit@k: share of questions whose right passage is in the top k; MRR@10: average of 1/rank of the first right passage):

| | Hit@1 | Hit@5 | Hit@10 | MRR@10 |
|---|---|---|---|---|
| Original version | 33.3 | 60.0 | 60.0 | 44.0 |
| **Current version** | **56.7** | **83.3** | **88.3** | **68.6** |

Both rows use the original answer phrases. Two of them were later corrected (one pointed at the wrong article of the amended UK GDPR, one accepted only one of two passages that answer the question); with the corrections the current version scores 58.3 / 86.7 / 90.0 / 70.6:

| Type | Hit@1 | Hit@5 | Hit@10 | MRR@10 |
|---|---|---|---|---|
| Legal (contract, GDPR) | 73.3 | 93.3 | 93.3 | 82.2 |
| Reports (10-Ks, Fed report) | 66.7 | 100.0 | 100.0 | 78.9 |
| Research papers | 46.7 | 80.0 | 80.0 | 61.7 |
| Technical (NIST, RFC) | 46.7 | 73.3 | 86.7 | 59.7 |

On 18 held-out questions, written after all settings were fixed and never used for tuning (`test/data/eval/heldout.json`), it scores 50.0 / 83.3 / 94.4 / 62.4. A search takes about 4 seconds (p50 4.2 s, p95 5.0 s), almost all of it in the reranker. Ingestion runs at about 17 chunks per second: a 12-page contract takes ~3 s, the 171-page Meta 10-K ~28 s (documents are processed one at a time, in the background).

**What a miss usually looks like.** Most remaining misses are questions asked in everyday words about something the document states in its own terms: "roll over" for *renew*, "the shortest password" for *memorized secrets SHALL be at least 8 characters*, "collect the username and password itself" for *the resource owner password credentials grant*. Asked with the document's terms, the same questions find the answer at rank 1–2. So: use the document's own terms when you know them, and treat *No strong match* as "not found with these words", not as "not in the documents".


**Check it on your own documents.** Results on public documents are a guide; what matters is your files. Create a git-ignored `test/data/eval/local/questions.json` in the same format (documents with paths, questions with an answer phrase from the right passage) and run `mix search.eval --questions test/data/eval/local/questions.json`.

## Configuration

Settings are in `config/config.exs` (compile time) and `config/runtime.exs` (environment variables).

| Setting | Default | Description |
|---------|---------|-------------|
| `Embed.model_repo` / `dimensions` | bge-small-en-v1.5 / 384 | Embedding model, pinned to a commit |
| `Chunker.target_tokens` | 300 | Preferred chunk size, in model tokens |
| `Chunker.overlap_tokens` | 45 | Overlap with the previous chunk (same section only) |
| `Rerank.model_repo` | bge-reranker-base | Cross-encoder; `RERANK_ENABLED=false` turns reranking off. `cross-encoder/ms-marco-MiniLM-L6-v2` searches in ~1 s with lower quality |
| `Search.rerank_candidates` | 20 | Candidates the reranker re-scores (search time grows with it) |
| `Search.strong_threshold` / `possible_threshold` | see config | Reranker probabilities for the match labels |
| `FileParser.max_text_length` | 5 000 000 | Maximum characters per document |
| `STORAGE_DIR` | `~/.local/share/ex_semantic_search/files` | Where original files are kept |

**Changing the embedding model** changes every vector: run `mix search.reindex --all` afterwards. If the new model has a different vector size, also update `dimensions` and add a migration that resizes `chunks.embedding` (see `priv/repo/migrations/004_professional_documents.exs`).

## Testing

```bash
mix test        # needs the database running; OCR tests are skipped without Tesseract
mix precommit   # compile warnings, unused deps, format, Credo, tests
```

The public test documents (contracts, regulations, reports, papers) are third-party works and are **not in the repository**. [`test/data/SOURCES.md`](test/data/SOURCES.md) lists where to download each one and where to put it. Without them, `mix test` skips the tests tagged `:test_documents` (it builds its own small PDFs for the rest), and `mix search.eval` evaluates only the documents it finds.

## Security Note

This is built for one person on their own machine: there are no user accounts, so anyone who can reach the app can read and delete documents. It listens on `127.0.0.1` in development. Before putting it on a network, add authentication (e.g. `mix phx.gen.auth`) and HTTPS.

Original files are served back only as PDFs or plain text in the browser (sandboxed); HTML and Office files are downloaded, never rendered inside the app.

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design, data flows and algorithms.

## License

[MIT](LICENSE). Test documents in `test/data` have their own licenses, listed in [`test/data/SOURCES.md`](test/data/SOURCES.md).
