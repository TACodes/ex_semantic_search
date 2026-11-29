defmodule ExSemanticSearch.Application do
  @moduledoc """
  OTP application supervision tree.

  Start order matters: interrupted ingestion jobs are reset before Oban
  starts, and Oban starts after the embedding and reranking servings so no
  job runs before the models are loaded. Models are warmed up (EXLA JIT
  compilation) at startup so no request pays that latency.
  """

  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    children =
      [
        ExSemanticSearchWeb.Telemetry,
        ExSemanticSearch.Repo,
        {DNSCluster,
         query: Application.get_env(:ex_semantic_search, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: ExSemanticSearch.PubSub},
        ExSemanticSearch.Cache,
        {Task.Supervisor, name: ExSemanticSearch.TaskSupervisor},
        {ExSemanticSearch.Recovery, :reset}
      ] ++
        ExSemanticSearch.Embed.child_specs() ++
        ExSemanticSearch.Rerank.child_specs() ++
        [
          {Oban, Application.fetch_env!(:ex_semantic_search, Oban)},
          {ExSemanticSearch.Recovery, :enqueue},
          ExSemanticSearchWeb.Endpoint
        ]

    opts = [strategy: :one_for_one, name: ExSemanticSearch.Supervisor]

    with {:ok, _pid} = result <- Supervisor.start_link(children, opts) do
      warm_up_servings()
      result
    end
  end

  @impl true
  def config_change(changed, _new, removed) do
    ExSemanticSearchWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  defp warm_up_servings do
    Logger.info("Warming up ML models...")
    ExSemanticSearch.Embed.warm_up!()
    ExSemanticSearch.Rerank.warm_up!()
    Logger.info("ML models warmed up")
  rescue
    e -> Logger.warning("ML model warm-up failed: #{Exception.message(e)}")
  catch
    :exit, reason -> Logger.warning("ML model warm-up failed: #{inspect(reason)}")
  end
end
