defmodule GsmlgAppAdminWeb.Api.V1.ResponsesController do
  @moduledoc """
  Stateless OpenAI Responses endpoint using the chat scope, model restrictions,
  prompt context and usage accounting of the existing Backplane gateway.
  """
  use GsmlgAppAdminWeb, :controller

  alias GsmlgAppAdmin.AI.BackplaneError
  alias GsmlgAppAdmin.AI.Gateway
  alias GsmlgAppAdminWeb.Api.V1.RequestHelpers
  alias GsmlgAppAdminWeb.Api.V1.ResponsesRequest
  alias GsmlgAppAdminWeb.Api.V1.StreamResponse
  alias GsmlgAppAdminWeb.Plugs.ApiKeyAuth

  @doc "Handles POST /api/v1/responses in JSON or SSE mode."
  @spec create(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def create(conn, params) do
    key = conn.assigns.api_key

    with true <- ApiKeyAuth.has_scope?(key, :chat_completions),
         {:ok, request} <- ResponsesRequest.parse(params),
         {:ok, :backplane} <- Gateway.resolve_provider(key, request.model) do
      respond(conn, key, request)
    else
      false ->
        error(conn, 403, "permission_error", "API key lacks 'chat_completions' scope.")

      {:error, "API key does not have" <> _ = reason} ->
        error(conn, 403, "permission_error", reason)

      {:error, reason} ->
        error(conn, 400, "invalid_request_error", reason)
    end
  end

  defp respond(conn, key, %{stream: true} = request) do
    StreamResponse.relay(conn, key, request, :chat_completions)
  end

  defp respond(conn, key, request) do
    case Gateway.chat(key, request, request_ip: RequestHelpers.client_ip(conn)) do
      {:ok, response} ->
        json(conn, response.raw_body)

      {:error, %BackplaneError{status: status} = reason} when is_integer(status) ->
        conn |> put_status(status) |> json(RequestHelpers.backplane_error_body(:openai, reason))

      {:error, _} ->
        error(conn, 502, "api_error", "Backplane response failed.")
    end
  end

  defp error(conn, status, type, message) do
    conn
    |> put_status(status)
    |> json(RequestHelpers.error_body(:openai, type, message))
    |> halt()
  end
end
