defmodule ExSemanticSearch.Rerank do
  @moduledoc """
  Cross-encoder reranking.

  A cross-encoder reads the query and a passage together and scores how well
  the passage answers the query. It is far more accurate than comparing two
  separately computed embeddings, but too slow to run over a whole library,
  so it re-scores only the top candidates from hybrid search.

  Scores are logits; `probability/1` maps them to 0..1, which the search
  page uses for its Strong / Possible / Weak labels.

  Configured at runtime (`config :ex_semantic_search, ExSemanticSearch.Rerank`):

    * `:enabled` - set to `false` to skip reranking (default `true`)
    * `:model_repo` - a Bumblebee repository of a sequence-classification
      model with a single relevance output
    * `:batch_size` - pairs per model call (default 4). Batches are padded
      to this size, so small batches waste less on a handful of pairs
  """

  @serving ExSemanticSearch.RerankServing
  @default_repo {:hf, "cross-encoder/ms-marco-MiniLM-L6-v2"}
  # Each (query, passage) pair is padded to the smallest of these that fits;
  # most pairs are 250-400 tokens, so fine steps save a lot over padding to 512
  @sequence_lengths [256, 320, 384, 448, 512]

  @doc "Whether reranking is enabled and its serving is running."
  @spec enabled?() :: boolean()
  def enabled? do
    Keyword.get(config(), :enabled, true) and Process.whereis(@serving) != nil
  end

  @doc "Name of the configured model, for display."
  @spec model_name() :: String.t()
  def model_name, do: config() |> Keyword.get(:model_repo, @default_repo) |> elem(1)

  @doc "Child specs for the reranking serving (none when disabled)."
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    if Keyword.get(config(), :enabled, true) do
      repo = Keyword.get(config(), :model_repo, @default_repo)
      batch_size = Keyword.get(config(), :batch_size, 4)

      {:ok, model_info} = Bumblebee.load_model(repo, architecture: :for_sequence_classification)
      {:ok, tokenizer} = Bumblebee.load_tokenizer(repo)

      serving =
        Bumblebee.Text.text_classification(model_info, tokenizer,
          scores_function: :none,
          top_k: 1,
          compile: [batch_size: batch_size, sequence_length: @sequence_lengths],
          defn_options: [compiler: EXLA]
        )

      [
        Supervisor.child_spec(
          {Nx.Serving,
           name: @serving, serving: serving, batch_size: batch_size, batch_timeout: 5},
          id: @serving
        )
      ]
    else
      []
    end
  end

  @doc "Compiles each input length up front so no search pays for it."
  @spec warm_up!() :: :ok
  def warm_up! do
    if enabled?() do
      for tokens <- @sequence_lengths do
        score("warm up", [String.duplicate("warm ", tokens - 10)])
      end
    end

    :ok
  end

  @doc "Scores each passage against the query. Higher is more relevant."
  @spec score(String.t(), [String.t()]) :: [float()]
  def score(_query, []), do: []

  # Pairs are sent one by one, concurrently: each is padded only to its own
  # length, and the serving batches pairs of the same length together.
  # Sending the list at once would pad every pair to the longest one.
  def score(query, passages) when is_binary(query) and is_list(passages) do
    passages
    |> Task.async_stream(
      fn passage -> Nx.Serving.batched_run(@serving, {query, passage}) end,
      max_concurrency: length(passages),
      ordered: true,
      timeout: 60_000
    )
    |> Enum.map(fn {:ok, %{predictions: [%{score: score} | _]}} -> score end)
  end

  @doc "Maps a score (logit) to a 0..1 relevance probability."
  @spec probability(float()) :: float()
  def probability(score), do: 1 / (1 + :math.exp(-score))

  defp config, do: Application.get_env(:ex_semantic_search, __MODULE__, [])
end
