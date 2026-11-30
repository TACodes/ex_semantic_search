defmodule ExSemanticSearch.Embed do
  @moduledoc """
  Text embedding with a BGE-style model via Bumblebee.

  Runs two `Nx.Serving` processes that share one loaded model: a query
  serving (short inputs, low latency) and a document serving (batched for
  ingestion throughput). Each is compiled for several input lengths so short
  texts don't pay for the longest one.

  The model's own tokenizer is kept for `count_tokens/1`, which the chunker
  uses so that no chunk is longer than the model can read.
  """

  @type embedding :: [float()]

  require Logger

  @query_serving ExSemanticSearch.QueryServing
  @document_serving ExSemanticSearch.DocumentServing

  @config Application.compile_env(:ex_semantic_search, __MODULE__, [])

  @model_repo Keyword.get(@config, :model_repo, {:hf, "BAAI/bge-small-en-v1.5"})
  @dimensions Keyword.get(@config, :dimensions, 384)
  @pooling Keyword.get(@config, :pooling, :cls_token_pooling)
  @max_tokens Keyword.get(@config, :max_tokens, 512)
  @query_prefix Keyword.get(
                  @config,
                  :query_prefix,
                  "Represent this sentence for searching relevant passages: "
                )
  @query_lengths Keyword.get(@config, :query_sequence_lengths, [64, 256])
  @document_lengths Keyword.get(
                      @config,
                      :document_sequence_lengths,
                      [128, 192, 256, 320, 384, 448, 512]
                    )

  # Whole batches sent to the document serving at once: one running, one
  # waiting, so the model never idles between batches
  @batches_in_flight 2
  @retry_delay_ms 1_000
  @query_batch_size Keyword.get(@config, :query_batch_size, 1)
  @query_batch_timeout Keyword.get(@config, :query_batch_timeout, 0)
  @document_batch_size Keyword.get(@config, :document_batch_size, 16)
  @document_batch_timeout Keyword.get(@config, :document_batch_timeout, 50)

  @tokenizer_key {__MODULE__, :tokenizer}

  @doc "Embedding vector size of the configured model."
  @spec dimensions() :: pos_integer()
  def dimensions, do: @dimensions

  @doc "Longest input, in tokens including special tokens, the model reads."
  @spec max_tokens() :: pos_integer()
  def max_tokens, do: @max_tokens

  @doc "Name of the configured model, for display."
  @spec model_name() :: String.t()
  def model_name, do: elem(@model_repo, 1)

  @doc """
  Returns child specs for the query and document `Nx.Serving` processes.

  The model and tokenizer are loaded once (downloaded and cached in
  `~/.cache/bumblebee` on first use) and shared by both servings.
  """
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    {:ok, model_info} = Bumblebee.load_model(@model_repo)
    {:ok, tokenizer} = Bumblebee.load_tokenizer(@model_repo)
    store_counting_tokenizer(tokenizer)

    [
      serving_child_spec(@query_serving, model_info, tokenizer,
        batch_size: @query_batch_size,
        batch_timeout: @query_batch_timeout,
        sequence_length: @query_lengths
      ),
      serving_child_spec(@document_serving, model_info, tokenizer,
        batch_size: @document_batch_size,
        batch_timeout: @document_batch_timeout,
        sequence_length: @document_lengths
      )
    ]
  end

  @doc """
  Runs dummy inputs of each compiled length through the servings to trigger
  EXLA JIT compilation, so no real request pays that latency.
  """
  @spec warm_up!() :: :ok
  def warm_up! do
    for length <- @query_lengths, do: run_serving(@query_serving, warm_up_text(length))
    for length <- @document_lengths, do: run_serving(@document_serving, warm_up_text(length))
    :ok
  end

  defp warm_up_text(tokens), do: String.duplicate("warm ", max(tokens - 8, 1))

  @doc """
  Embeds a search query (with the model's query instruction prefix). Results
  are cached. Use this for search queries.
  """
  @spec embed_query!(String.t()) :: embedding()
  def embed_query!(text) when is_binary(text) do
    cache_key = normalize_query(text)

    case ExSemanticSearch.Cache.get_query_embedding(cache_key) do
      nil ->
        embedding = run_serving(@query_serving, @query_prefix <> text)
        ExSemanticSearch.Cache.put_query_embedding(cache_key, embedding)
        embedding

      cached ->
        cached
    end
  end

  @doc "Embeds one document chunk (no prefix)."
  @spec embed_document!(String.t()) :: embedding()
  def embed_document!(text) when is_binary(text) do
    run_serving(@document_serving, text)
  end

  @doc """
  Embeds a list of document chunks (no prefix). Results are in input order.

  Chunks are sorted by token count and sent as whole batches, two at a
  time, so each batch is padded only to its own longest chunk. Sent one by
  one, chunks of different lengths split the serving's batches into
  partial batches that cost as much as full ones (2.8x slower on a 10-K,
  same vectors). A batch that fails is retried once.

  ## Options

    * `:progress_fn` - called after each batch with `{done, total}`

  """
  @spec embed_documents!([String.t()], keyword()) :: [embedding()]
  def embed_documents!(texts, opts \\ []) when is_list(texts) do
    progress_fn = Keyword.get(opts, :progress_fn)
    total = length(texts)

    texts
    |> Enum.zip(count_tokens(texts))
    |> Enum.with_index()
    |> Enum.sort_by(fn {{_text, tokens}, _index} -> tokens end)
    |> Enum.chunk_every(@document_batch_size)
    |> Task.async_stream(&embed_batch_with_retry/1,
      max_concurrency: @batches_in_flight,
      timeout: 120_000
    )
    |> Enum.flat_map_reduce(0, fn
      {:ok, embedded}, done ->
        done = done + length(embedded)
        if progress_fn, do: progress_fn.({done, total})
        {embedded, done}

      {:exit, reason}, done ->
        raise "Embedding failed after #{done}/#{total} chunks: #{inspect(reason)}"
    end)
    |> elem(0)
    |> Enum.sort_by(fn {index, _embedding} -> index end)
    |> Enum.map(fn {_index, embedding} -> embedding end)
  end

  defp embed_batch_with_retry(items) do
    embed_batch(items)
  rescue
    e ->
      Logger.warning("Embedding batch failed, retrying once: #{Exception.message(e)}")
      Process.sleep(@retry_delay_ms)
      embed_batch(items)
  end

  defp embed_batch(items) do
    texts = Enum.map(items, fn {{text, _tokens}, _index} -> text end)

    items
    |> Enum.zip(Nx.Serving.batched_run(@document_serving, texts))
    |> Enum.map(fn {{_text_tokens, index}, %{embedding: tensor}} ->
      {index, Nx.to_flat_list(tensor)}
    end)
  end

  @doc """
  Counts tokens with the model's tokenizer, without special tokens and
  without truncation. Falls back to an estimate if the model isn't loaded.
  """
  @spec count_tokens([String.t()]) :: [non_neg_integer()]
  def count_tokens([]), do: []

  def count_tokens(texts) when is_list(texts) do
    case :persistent_term.get(@tokenizer_key, nil) do
      nil ->
        ExSemanticSearch.Chunker.estimate_tokens(texts)

      tokenizer ->
        {:ok, encodings} =
          Tokenizers.Tokenizer.encode_batch(tokenizer, texts, add_special_tokens: false)

        Enum.map(encodings, &Tokenizers.Encoding.get_length/1)
    end
  end

  @doc """
  The token budget for chunk text sent to `embed_documents!/2`: the model
  maximum minus its two special tokens.
  """
  @spec chunk_token_limit() :: pos_integer()
  def chunk_token_limit, do: @max_tokens - 2

  defp store_counting_tokenizer(%{native_tokenizer: native}) do
    native =
      native
      |> Tokenizers.Tokenizer.disable_truncation()
      |> Tokenizers.Tokenizer.disable_padding()

    :persistent_term.put(@tokenizer_key, native)
  end

  defp serving_child_spec(name, model_info, tokenizer, opts) do
    batch_size = Keyword.fetch!(opts, :batch_size)

    serving =
      Bumblebee.Text.text_embedding(model_info, tokenizer,
        output_attribute: :hidden_state,
        output_pool: @pooling,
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
