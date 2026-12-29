defmodule GsmlgAppAdminWeb.Api.V1.ModelsController do
  @moduledoc """
  OpenAI-compatible models listing endpoint.

  Handles `GET /api/v1/models` to return available models for the authenticated key.
  """

  use GsmlgAppAdminWeb, :controller

  alias GsmlgAppAdmin.AI.BackplaneError
  alias GsmlgAppAdmin.AI.Gateway
  alias GsmlgAppAdmin.Mobile
  alias GsmlgAppAdminWeb.Api.V1.RequestHelpers
  alias GsmlgAppAdminWeb.Plugs.ApiKeyAuth

  def index(conn, params) do
    api_key = conn.assigns.api_key

    if ApiKeyAuth.has_scope?(api_key, :models_list) do
      case Gateway.list_models(api_key) do
        {:ok, models} ->
          models =
            if conn.assigns[:mobile] && params["api"] == "chat_completions",
              do: Mobile.chat_models(models),
              else: models

          json(conn, %{object: "list", data: models})

        {:error, %BackplaneError{} = error} ->
          conn
          |> put_status(RequestHelpers.backplane_error_status(error))
          |> json(RequestHelpers.backplane_error_body(:openai, error))
      end
    else
      conn
      |> put_status(403)
      |> json(%{
        error: %{message: "API key lacks 'models_list' scope.", type: "permission_error"}
      })
      |> halt()
    end
  end
end
