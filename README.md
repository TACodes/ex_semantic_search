# ExSemanticSearch

[![CI](https://github.com/TACodes/ex_semantic_search/actions/workflows/ci.yml/badge.svg)](https://github.com/TACodes/ex_semantic_search/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A hybrid semantic search engine built with Elixir, Phoenix LiveView, and PostgreSQL + pgvector.

Upload documents (PDF, TXT, Markdown) or paste raw text, then search by *meaning*, not just keywords. ExSemanticSearch combines vector-similarity search with full-text keyword search and merges the results using Reciprocal Rank Fusion (RRF) for best-of-both-worlds retrieval.

## Features

- **Hybrid search**: vector cosine-distance + PostgreSQL full-text search (supports `"phrases"`, `or`, `-exclude`), merged via RRF
- **Local ML inference**: the BAAI/bge-small-en-v1.5 transformer model runs entirely on your machine via Nx/EXLA
- **Intelligent chunking**: hierarchical split by headings, paragraphs and sentences, with configurable overlap
- **Real-time UI**: Phoenix LiveView with async search and ingestion, live ingestion progress, and stale-result protection
- **ETS caching**: query embeddings (30 min) and search results (25 min) cached in memory with automatic sweep
- **Context expansion**: optionally fetch neighbouring chunks around each result for surrounding context
- **File parsing**: PDF, TXT, and Markdown extraction via ExtractousEx (Apache Tika bindings)

## Tech Stack

| Layer | Technology |
|-------|------------|
| Language | Elixir 1.17+ / OTP 26+ |
| Web | Phoenix 1.8, LiveView 1.2 |
| Database | PostgreSQL 18 + pgvector |
| ML Runtime | Nx 1.0, EXLA 1.0, Bumblebee 0.8 |
| Embedding Model | BAAI/bge-small-en-v1.5 (384-dim) |
| CSS | Tailwind CSS v4 |
| HTTP Server | Bandit |

## Prerequisites

- **Elixir** >= 1.17 and **Erlang/OTP** >= 26
- **PostgreSQL** with the [pgvector](https://github.com/pgvector/pgvector) extension (Docker Compose setup included)
- **C compiler** (e.g. `gcc` or `clang`), required by EXLA
- **Docker & Docker Compose** (recommended for PostgreSQL)

## Getting Started

```bash
# 1. Clone the repository
git clone https://github.com/TACodes/ex_semantic_search.git
cd ex_semantic_search

# 2. Start PostgreSQL with pgvector via Docker
make start

# 3. Install dependencies and set up the database
mix setup

# 4. Start the Phoenix server
mix phx.server
```

Visit [localhost:4000](http://localhost:4000).

On first startup the embedding model (~134 MB) is downloaded from HuggingFace and cached in `~/.cache/bumblebee/huggingface/`.

### Using an existing PostgreSQL server

Instead of Docker you can use any PostgreSQL server that has pgvector installed. Create the role the dev and test configs expect. It must be a superuser, because pgvector is not a trusted extension and the migration runs `CREATE EXTENSION vector`:

```sql
CREATE ROLE ex_semantic_search WITH LOGIN SUPERUSER PASSWORD 'ex_semantic_search_dev';
```

These credentials are for local development only. In production the app reads `DATABASE_URL` (see [`.env.example`](.env.example)).

## Usage

1. **Add a document**: upload a file or paste text in the "Add Document" section.
2. **Search**: type a query and hit Enter. Results are ranked by hybrid relevance with percentage scores.
3. **Manage documents**: view and delete ingested documents from the document list.

### Mix tasks

| Command | Description |
|---------|-------------|
| `mix benchmark` | Ingest the sample 10-K filings in `test/data`, time ingestion and search, then remove only the documents it added |
| `mix reembed` | Re-embed all stored chunks with the currently configured model (run after changing `Embed.model_repo`) |

### Make targets

| Command | Description |
|---------|-------------|
| `make start` / `make stop` | Start (waits until healthy) or stop the PostgreSQL container |
| `make db-reset` | Drop, recreate, migrate and seed the dev database |
| `make server` | Start the Phoenix server |
| `make test` | Run the test suite |
| `make docker-clean` | Remove this project's containers and volume (**deletes DB data**) |

## Configuration

Key settings live in `config/config.exs`:

| Setting | Default | Description |
|---------|---------|-------------|
| `Chunker.chunk_size` | 1000 | Max characters per chunk |
| `Chunker.overlap` | 200 | Overlap characters between consecutive chunks |
| `Cache.embedding_ttl_ms` | 30 min | TTL for cached query embeddings |
| `Cache.search_results_ttl_ms` | 25 min | TTL for cached search results |
| `Cache.max_entries` | 10 000 | Max entries per ETS cache table |
| `Search.rrf_k` | 60 | RRF smoothing constant (higher = more uniform ranking) |
| `Embed.model_repo` | `BAAI/bge-small-en-v1.5` | HuggingFace model repository, pinned to a commit |
| `Embed.document_batch_size` | 32 | Batch size for document embedding (EXLA compile and runtime) |
| `FileParser.max_text_length` | 5 000 000 | Max extracted text length in characters |

These are read at compile time, so recompile after changing them.

## Testing

```bash
# Run the full test suite (needs the database running)
mix test

# Run all checks: compile warnings, unused deps, format, Credo, tests
mix precommit
```

## Project Layout

```
lib/
  ex_semantic_search/
    application.ex   # supervision tree, Nx.Serving processes, model warm-up
    chunker.ex       # hierarchical text chunking with overlap
    embed.ex         # query/document embedding via Bumblebee
    search.ex        # hybrid search + Reciprocal Rank Fusion
    store.ex         # document ingestion, listing, deletion
    cache.ex         # ETS cache for embeddings and results
    file_parser.ex   # PDF/TXT/MD text extraction
    schemas/         # Ecto schemas (Document, Chunk)
  ex_semantic_search_web/
    live/search_live.ex  # the single-page LiveView UI
  mix/tasks/         # mix benchmark, mix reembed
priv/repo/migrations # pgvector extension, HNSW + GIN indexes
```

## Security Note

This is a single-user demo: there is no authentication, so anyone who can reach the app can add and delete documents. Run it locally, or add authentication (e.g. `mix phx.gen.auth`) before deploying it publicly.

## Architecture

See [ARCHITECTURE.md](ARCHITECTURE.md) for a deep dive into the system design, data flows, module breakdown, algorithms (RRF, HNSW, chunking), and embedding model details.

## License

[MIT](LICENSE)
