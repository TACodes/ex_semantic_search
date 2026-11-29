defmodule ExSemanticSearch.CLI do
  @moduledoc false
  # Helpers for mix tasks, which may run while the web server is running.

  @doc """
  Starts the application without job processing or startup recovery, so a
  mix task never takes over or resets the server's ingestion jobs.
  """
  def start_app do
    oban = Application.fetch_env!(:ex_semantic_search, Oban)

    Application.put_env(
      :ex_semantic_search,
      Oban,
      Keyword.merge(oban, queues: false, plugins: false)
    )

    Application.put_env(:ex_semantic_search, :recovery, false)

    # Tasks that run in the test environment (search.eval, benchmark) must
    # not use the test sandbox pool: it drops connections held longer than
    # its ownership timeout, which a long ingestion does
    repo = Application.get_env(:ex_semantic_search, ExSemanticSearch.Repo, [])

    if repo[:pool] == Ecto.Adapters.SQL.Sandbox do
      Application.put_env(:ex_semantic_search, ExSemanticSearch.Repo, Keyword.delete(repo, :pool))
    end

    Mix.Task.run("app.start")
    # SQL debug logs would print every embedding vector
    Logger.configure(level: :warning)
  end

  @doc """
  Points the repo and file storage at a separate database, for tasks that
  ingest throwaway documents (`search.eval`, `benchmark`). Call it before
  the repo starts.
  """
  def use_scratch_database(name) do
    repo = Application.get_env(:ex_semantic_search, ExSemanticSearch.Repo, [])

    Application.put_env(
      :ex_semantic_search,
      ExSemanticSearch.Repo,
      Keyword.put(repo, :database, name)
    )

    Application.put_env(:ex_semantic_search, ExSemanticSearch.Storage,
      root: Path.join([File.cwd!(), "tmp", name <> "_storage"])
    )
  end

  @doc ~s(Formats seconds as "1m 05s" or "12.3s".)
  def duration(seconds) when seconds >= 60 do
    minutes = trunc(seconds / 60)
    "#{minutes}m #{String.pad_leading("#{round(seconds - minutes * 60)}", 2, "0")}s"
  end

  def duration(seconds), do: "#{Float.round(seconds * 1.0, 1)}s"
end
