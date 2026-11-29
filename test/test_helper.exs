# Stored originals from earlier runs; the database is rolled back per test
File.rm_rf!(ExSemanticSearch.Storage.root())

# OCR tests need Tesseract (sudo apt install tesseract-ocr)
exclude = if ExSemanticSearch.FileParser.ocr_available?(), do: [], else: [:ocr]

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
