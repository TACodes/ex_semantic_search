defmodule ExSemanticSearch.Recovery do
  @moduledoc """
  Startup housekeeping for a single-node install.

  Runs once, before Oban starts: ingestion jobs left "executing" by a crash
  or shutdown are made available again (otherwise Oban would wait for its
  rescue timeout), and documents left "processing" go back to "queued".
  After Oban has started, `enqueue_pending/0` makes sure every queued or
  outdated document has a job.

  Disabled in tests and in mix tasks, which run beside the server and must
  not touch its jobs (`config :ex_semantic_search, :recovery, false`).
  """

  import Ecto.Query, only: [from: 2]
  require Logger

  alias ExSemanticSearch.Repo
  alias ExSemanticSearch.Schemas.Document
  alias ExSemanticSearch.Workers.IngestWorker

  @doc false
  def child_spec(step) do
    %{id: {__MODULE__, step}, start: {__MODULE__, :start_link, [step]}, restart: :temporary}
  end

  @doc false
  def start_link(step) do
    if enabled?(), do: run(step)
    :ignore
  end

  # Housekeeping must never stop the app from starting, e.g. before
  # `mix ecto.migrate` has created the tables
  defp run(step) do
    case step do
      :reset -> reset_interrupted()
      :enqueue -> enqueue_pending()
    end
  rescue
    e in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning("Startup recovery (#{step}) skipped: #{Exception.message(e)}")
  end

  defp enabled?, do: Application.get_env(:ex_semantic_search, :recovery, true)

  @doc "Makes interrupted ingestion jobs runnable again."
  def reset_interrupted do
    {jobs, _} =
      Repo.update_all(
        from(j in Oban.Job, where: j.state == "executing" and j.queue == "ingest"),
        set: [state: "available"]
      )

    {docs, _} =
      Repo.update_all(from(d in Document, where: d.status == "processing"),
        set: [status: "queued"]
      )

    if jobs + docs > 0,
      do: Logger.info("Recovered #{jobs} interrupted ingestion job(s), #{docs} document(s)")

    :ok
  end

  @doc "Queues a job for every document waiting to be (re)indexed."
  def enqueue_pending do
    ids =
      Repo.all(from(d in Document, where: d.status in ["queued", "needs_reindex"], select: d.id))

    Enum.each(ids, &IngestWorker.enqueue/1)
    if ids != [], do: Logger.info("Queued #{length(ids)} document(s) for indexing")
    :ok
  end
end
