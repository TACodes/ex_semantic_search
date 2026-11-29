defmodule ExSemanticSearch.Workers.IngestWorker do
  @moduledoc """
  Background job that processes (or re-processes) one document.

  Jobs live in PostgreSQL (Oban), so queued documents survive a closed tab
  or an app restart. Temporary failures are retried; a file that can't be
  read fails immediately with a message shown in the library.
  """

  use Oban.Worker,
    queue: :ingest,
    max_attempts: 3,
    unique: [keys: [:document_id], states: [:available, :scheduled, :retryable]]

  require Logger
  alias ExSemanticSearch.Store

  @doc "Queues processing of a document."
  @spec enqueue(integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(document_id), do: %{document_id: document_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"document_id" => id}, attempt: attempt, max_attempts: max}) do
    case Store.get_document(id) do
      nil ->
        {:cancel, "document #{id} was deleted"}

      doc ->
        doc |> safe_process() |> result(doc, attempt, max)
    end
  end

  defp result({:ok, _doc}, _doc_before, _attempt, _max), do: :ok
  defp result({:error, {:permanent, message}}, _doc, _attempt, _max), do: {:cancel, message}

  defp result({:error, reason}, doc, attempt, max) do
    message = format(reason)
    Logger.warning("Ingestion of document #{doc.id} failed (attempt #{attempt}): #{message}")
    # Out of retries: show the reason in the library instead of "processing"
    if attempt >= max, do: Store.mark_failed(doc, message)
    {:error, message}
  end

  defp safe_process(doc) do
    Store.process(doc)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp format(reason) when is_binary(reason), do: reason
  defp format(reason), do: inspect(reason)
end
