defmodule ExSemanticSearchWeb.Router do
  @moduledoc false

  use ExSemanticSearchWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {ExSemanticSearchWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  scope "/", ExSemanticSearchWeb do
    pipe_through :browser

    live "/", SearchLive
    live "/documents", LibraryLive
    get "/documents/:id/file", DocumentFileController, :show
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:ex_semantic_search, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: ExSemanticSearchWeb.Telemetry
    end
  end
end
