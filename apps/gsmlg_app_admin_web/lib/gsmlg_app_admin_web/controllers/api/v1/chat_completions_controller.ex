defmodule GsmlgAppAdminWeb.Api.V1.ChatCompletionsController do
  @moduledoc """
  OpenAI-compatible chat completions endpoint.

  Handles `POST /api/v1/chat/completions` with standard OpenAI request/response format.
  Supports both streaming (SSE) and non-streaming modes.
  """

  use GsmlgAppAdminWeb, :controller

  require Logger

  alias GsmlgAppAdmin.AI.BackplaneError
  alias GsmlgAppAdmin.AI.Gateway
  alias GsmlgAppAdminWeb.Api.V1.RequestHelpers
  alias GsmlgAppAdminWeb.Api.V1.StreamResponse
  alias GsmlgAppAdminWeb.Plugs.ApiKeyAuth

  def create(conn, params) do
    api_key = conn.assigns.api_key

    if ApiKeyAuth.has_scope?(api_key, :chat_completions) do
      case RequestHelpers.validate_model(params["model"]) do
        {:error, message} ->
          conn
          |> put_status(400)
          |> json(%{error: %{message: message, type: "invalid_request_error"}})

        {:ok, _model} ->
          normalized = RequestHelpers.chat_request(params, :openai)

          cond do
            normalized.messages == [] ->
              conn
              |> put_status(400)
              |> json(%{
                error: %{
                  message: "messages is required and must be non-empty.",
                  type: "invalid_request_error"
                }
              })

            normalized.stream ->
              stream_response(conn, api_key, normalized)

            true ->
              non_stream_response(conn, api_key, normalized)
          end
      end
    else
      conn
      |> put_status(403)
      |> json(%{
        error: %{message: "API key lacks 'chat_completions' scope.", type: "permission_error"}
      })
      |> halt()
    end
  end

  defp non_stream_response(conn, api_key, request) do
    case Gateway.chat(api_key, request, request_ip: RequestHelpers.client_ip(conn)) do
      {:ok, response} ->
        json(conn, response.raw_body)

      {:error, %BackplaneError{} = error} ->
        conn
        |> put_status(RequestHelpers.backplane_error_status(error))
        |> json(RequestHelpers.backplane_error_body(:openai, error))

      {:error, "API key does not have" <> _ = reason} ->
        conn
        |> put_status(403)
        |> json(%{error: %{message: reason, type: "permission_error"}})

      {:error, reason} ->
        Logger.error("Chat completions error: #{inspect(reason)}")

        conn
        |> put_status(500)
        |> json(%{error: %{message: "An internal error occurred.", type: "server_error"}})
    end
  end

  defp stream_response(conn, api_key, request) do
    case Gateway.resolve_provider(api_key, request.model) do
      {:error, "API key does not have" <> _ = reason} ->
        conn
        |> put_status(403)
        |> json(%{error: %{message: reason, type: "permission_error"}})

      {:error, reason} ->
        Logger.error("Stream pre-validation error: #{inspect(reason)}")

        conn
        |> put_status(500)
        |> json(%{error: %{message: "An internal error occurred.", type: "server_error"}})

      {:ok, :backplane} ->
        StreamResponse.relay(conn, api_key, request, :chat_completions)
    end
  end
end
