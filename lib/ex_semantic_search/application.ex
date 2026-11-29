defmodule ExSemanticSearch.Application do
  @moduledoc """
  OTP Application supervision tree for ExSemanticSearch.

  Starts the Ecto repo, Phoenix endpoint, ETS cache, PubSub,
  and two `Nx.Serving` processes (query and document embeddings).
  Warms up ML models at startup to avoid first-request JIT latency.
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
        {Task.Supervisor, name: ExSemanticSearch.TaskSupervisor}
      ] ++
        ExSemanticSearch.Embed.child_specs() ++
        [ExSemanticSearchWeb.Endpoint]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: ExSemanticSearch.Supervisor]

    with {:ok, _pid} = result <- Supervisor.start_link(children, opts) do
      warm_up_servings()
      result
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    ExSemanticSearchWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # Triggers EXLA JIT compilation at startup rather than on the first real
  # user request. Blocks until complete so no request pays the JIT latency.
  defp warm_up_servings do
    Logger.info("Warming up ML models...")
    ExSemanticSearch.Embed.warm_up!()
    Logger.info("ML models warmed up successfully")
  rescue
    e -> Logger.warning("ML model warm-up failed: #{Exception.message(e)}")
  catch
    :exit, reason -> Logger.warning("ML model warm-up failed: #{inspect(reason)}")
  end
end
