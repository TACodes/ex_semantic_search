defmodule ExSemanticSearch.Embed do
  @moduledoc """
  Text embedding pipeline using BAAI/bge-small-en-v1.5.

  Runs two `Nx.Serving` processes that share one loaded model: a query serving
  (short sequences, low latency) and a document serving (longer sequences,
  batched for ingestion throughput). Query embeddings are cached via
  `ExSemanticSearch.Cache`.
  """

  require Logger

  @type embedding :: [float()]

  @query_serving ExSemanticSearch.QueryServing
  @document_serving ExSemanticSearch.DocumentServing

  @query_sequence_length 64
  @document_sequence_length 256

  @config Application.compile_env(:ex_semantic_search, __MODULE__, [])

  @model_repo Keyword.get(@config, :model_repo, {:hf, "BAAI/bge-small-en-v1.5"})
  @query_prefix Keyword.get(
                  @config,
                  :query_prefix,
                  "Represent this sentence for searching relevant passages: "
                )
  # Controls Task.async_stream concurrency for parallel embedding calls.
  # This is distinct from the Nx.Serving batch sizes below.
  @embed_concurrency Keyword.get(@config, :embed_concurrency, 32)

  # Nx.Serving batch settings. The batch size is also the EXLA compile batch
  # size, so the two can never disagree.
  @query_batch_size Keyword.get(@config, :query_batch_size, 1)
  @query_batch_timeout Keyword.get(@config, :query_batch_timeout, 0)
  @document_batch_size Keyword.get(@config, :document_batch_size, 32)
  @document_batch_timeout Keyword.get(@config, :document_batch_timeout, 50)

  @doc """
  Returns child specs for the query and document `Nx.Serving` processes.

  The model and tokenizer are loaded once (downloading and caching them in
  `~/.cache/bumblebee` on first use) and shared by both servings.
  """
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    {:ok, model_info} = Bumblebee.load_model(@model_repo)
    {:ok, tokenizer} = Bumblebee.load_tokenizer(@model_repo)

    [
      serving_child_spec(@query_serving, model_info, tokenizer,
        batch_size: @query_batch_size,
        batch_timeout: @query_batch_timeout,
        sequence_length: @query_sequence_length
      ),
      serving_child_spec(@document_serving, model_info, tokenizer,
        batch_size: @document_batch_size,
        batch_timeout: @document_batch_timeout,
        sequence_length: @document_sequence_length
      )
    ]
  end

  @doc """
  Runs one dummy input through each serving to trigger EXLA JIT compilation,
  so no real request pays that latency.
  """
  @spec warm_up!() :: :ok
  def warm_up! do
    run_serving(@query_serving, "warmup")
    run_serving(@document_serving, "warmup")
    :ok
  end

  @doc """
  Embeds a single query text with the bge query prefix and caches the result.
  Use this for search queries.
  """
  @spec embed_query!(String.t()) :: embedding()
  def embed_query!(text) when is_binary(text) do
    cache_key = normalize_query(text)

    case ExSemanticSearch.Cache.get_query_embedding(cache_key) do
      nil ->
        Logger.debug("Query embedding cache miss for #{inspect(cache_key)}")
        embedding = run_serving(@query_serving, @query_prefix <> text)
        ExSemanticSearch.Cache.put_query_embedding(cache_key, embedding)
        embedding

      cached ->
        Logger.debug("Query embedding cache hit for #{inspect(cache_key)}")
        cached
    end
  end

  @doc """
  Embeds a single document text WITHOUT the query prefix.
  Use this for document chunks during ingestion.
  """
  @spec embed_document!(String.t()) :: embedding()
  def embed_document!(text) when is_binary(text) do
    run_serving(@document_serving, text)
  end

  @doc """
  Embeds a list of document texts in batches (no prefix).
  Use this for bulk document chunk embedding during ingestion.

  ## Options

    * `:progress_fn` - called after each embedding completes with `{done, total}`

  """
  @spec embed_documents!([String.t()], keyword()) :: [embedding()]
  def embed_documents!(texts, opts \\ []) when is_list(texts) do
    progress_fn = Keyword.get(opts, :progress_fn)
    total = length(texts)
    Logger.debug("Embedding #{total} document chunks")

    texts
    |> Task.async_stream(&embed_document!/1,
      max_concurrency: @embed_concurrency,
      timeout: 120_000,
      ordered: true
    )
    |> Enum.map_reduce(0, fn
      {:ok, embedding}, done ->
        done = done + 1
        if progress_fn, do: progress_fn.({done, total})
        {embedding, done}

      {:exit, reason}, done ->
        raise "Embedding task failed on chunk #{done + 1}/#{total}: #{inspect(reason)}"
    end)
    |> elem(0)
  end

  defp serving_child_spec(name, model_info, tokenizer, opts) do
    batch_size = Keyword.fetch!(opts, :batch_size)

    serving =
      Bumblebee.Text.text_embedding(model_info, tokenizer,
        output_attribute: :hidden_state,
        output_pool: :mean_pooling,
        embedding_processor: :l2_norm,
        compile: [batch_size: batch_size, sequence_length: Keyword.fetch!(opts, :sequence_length)],
        defn_options: [compiler: EXLA]
      )

    Supervisor.child_spec(
      {Nx.Serving,
       name: name,
       serving: serving,
       batch_size: batch_size,
       batch_timeout: Keyword.fetch!(opts, :batch_timeout)},
      id: name
    )
  end

  defp run_serving(serving_name, text) do
    %{embedding: tensor} = Nx.Serving.batched_run(serving_name, text)
    Nx.to_flat_list(tensor)
  end

  defp normalize_query(text) do
    text
    |> String.trim()
    |> String.downcase()
    |> String.normalize(:nfc)
    |> String.replace(~r/\s+/, " ")
  end
end
