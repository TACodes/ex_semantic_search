# Stored originals from earlier runs; the database is rolled back per test
File.rm_rf!(ExSemanticSearch.Storage.root())

# OCR tests need Tesseract (sudo apt install tesseract-ocr)
exclude = if ExSemanticSearch.FileParser.ocr_available?(), do: [], else: [:ocr]

# Third-party test documents are not in the repository (test/data/SOURCES.md
# says where to get them); tests tagged :test_documents run only when they're
# all present
documents_present? =
  ~w(meta-10-k.pdf goog-10-k.md eval/cuad-master-supply-agreement.pdf eval/nist-sp-800-63b.pdf
     eval/rfc9700.docx eval/gdpr-uk.html eval/scanned-contract-page.pdf)
  |> Enum.all?(&File.exists?(Path.join([__DIR__, "data", &1])))

exclude = if documents_present?, do: exclude, else: [:test_documents | exclude]

ExUnit.start(exclude: exclude)
Ecto.Adapters.SQL.Sandbox.mode(ExSemanticSearch.Repo, :manual)

# Force an immediate exit after tests complete, skipping atexit handlers.
# EXLA's XLA NIF can segfault (exit code 139) during normal VM shutdown
# when C++ destructors run. Using flush: false bypasses these destructors.
# This is safe because all tests and on_exit callbacks have already run.
ExUnit.after_suite(fn %{failures: failures} ->
  exit_code = if failures == 0, do: 0, else: 1
  :erlang.halt(exit_code, [{:flush, false}])
end)
