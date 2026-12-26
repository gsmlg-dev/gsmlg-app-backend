defmodule GsmlgAppAdminWeb.Api.V1.MessagesController do
  @moduledoc """
  Anthropic-compatible Messages API endpoint.

  Handles `POST /api/v1/messages` with Anthropic Messages API request/response format.
  Supports both streaming (SSE with Anthropic event types) and non-streaming modes.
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

    if ApiKeyAuth.has_scope?(api_key, :messages) do
      case RequestHelpers.validate_model(params["model"]) do
        {:error, message} ->
          conn
          |> put_status(400)
          |> json(%{
            type: "error",
            error: %{type: "invalid_request_error", message: message}
          })

        {:ok, _model} ->
          normalized = RequestHelpers.chat_request(params, :anthropic)

          cond do
            normalized.messages == [] ->
              conn
              |> put_status(400)
              |> json(%{
                type: "error",
                error: %{
                  type: "invalid_request_error",
                  message: "messages is required and must be non-empty."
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
        type: "error",
        error: %{type: "permission_error", message: "API key lacks 'messages' scope."}
      })
      |> halt()
    end
  end

  defp non_stream_response(conn, api_key, request) do
    case Gateway.chat(api_key, request,
           scope: :messages,
           request_ip: RequestHelpers.client_ip(conn)
         ) do
      {:ok, response} ->
        json(conn, response.raw_body)

      {:error, %BackplaneError{} = error} ->
        conn
        |> put_status(RequestHelpers.backplane_error_status(error))
        |> json(RequestHelpers.backplane_error_body(:anthropic, error))

      {:error, "API key does not have" <> _ = reason} ->
        conn
        |> put_status(403)
        |> json(%{
          type: "error",
          error: %{type: "permission_error", message: reason}
        })

      {:error, reason} ->
        Logger.error("Messages API error: #{inspect(reason)}")

        conn
        |> put_status(500)
        |> json(%{
          type: "error",
          error: %{type: "api_error", message: "An internal error occurred."}
        })
    end
  end

  defp stream_response(conn, api_key, request) do
    case Gateway.resolve_provider(api_key, request.model) do
      {:error, "API key does not have" <> _ = reason} ->
        conn
        |> put_status(403)
        |> json(%{
          type: "error",
          error: %{type: "permission_error", message: reason}
        })

      {:error, reason} ->
        Logger.error("Stream pre-validation error: #{inspect(reason)}")

        conn
        |> put_status(500)
        |> json(%{
          type: "error",
          error: %{type: "api_error", message: "An internal error occurred."}
        })

      {:ok, :backplane} ->
        StreamResponse.relay(conn, api_key, request, :messages)
    end
  end
end
