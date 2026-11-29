defmodule ExSemanticSearch.Repo do
  @moduledoc false

  use Ecto.Repo,
    otp_app: :ex_semantic_search,
    adapter: Ecto.Adapters.Postgres,
    types: ExSemanticSearch.PostgrexTypes
end
