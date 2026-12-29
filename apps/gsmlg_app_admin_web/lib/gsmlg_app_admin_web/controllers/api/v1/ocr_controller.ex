defmodule GsmlgAppAdminWeb.Api.V1.OcrController do
  @moduledoc """
  OCR endpoint for extracting text from images.

  Handles `POST /api/v1/ocr`.
  """

  use GsmlgAppAdminWeb, :controller

  require Logger

  alias GsmlgAppAdmin.AI.BackplaneError
  alias GsmlgAppAdmin.AI.Gateway
  alias GsmlgAppAdmin.Mobile
  alias GsmlgAppAdminWeb.Api.V1.RequestHelpers
  alias GsmlgAppAdminWeb.Plugs.ApiKeyAuth

  # A mobile device can only submit an inline image. The server chooses the
  # model and prompt and never downloads a client-supplied URL.
  def create(%{assigns: %{mobile: _, api_key: key}} = conn, _params) do
    with true <- ApiKeyAuth.has_scope?(key, :ocr),
         model when is_binary(model) <- Mobile.ocr_model(key.allowed_models) do
      mobile_image(conn, key, model, conn.body_params)
    else
      _ -> conn |> put_status(403) |> json(%{error: %{message: "OCR is disabled."}})
    end
  end

  def create(conn, params) do
    api_key = conn.assigns.api_key

    if ApiKeyAuth.has_scope?(api_key, :ocr) do
      case RequestHelpers.validate_image_url(params["image"]) do
        {:error, message} ->
          conn
          |> put_status(400)
          |> json(%{error: %{message: message, type: "invalid_request_error"}})

        :ok ->
          handle_ocr(conn, api_key, params)
      end
    else
      conn
      |> put_status(403)
      |> json(%{error: %{message: "API key lacks 'ocr' scope.", type: "permission_error"}})
      |> halt()
    end
  end

  defp mobile_image(conn, key, model, %{"image" => image} = body) when map_size(body) == 1 do
    if inline_image?(image) do
      handle_ocr(conn, key, %{"model" => model, "image" => image})
    else
      image_error(conn)
    end
  end

  defp mobile_image(conn, _, _, _), do: image_error(conn)

  defp image_error(conn) do
    conn
    |> put_status(422)
    |> json(%{error: %{message: "Provide one inline PNG or JPEG up to 3 MiB."}})
  end

  defp inline_image?("data:image/png;base64," <> data),
    do: valid_header?(data, <<137, "PNG", 13, 10, 26, 10>>)

  defp inline_image?("data:image/jpeg;base64," <> data),
    do: valid_header?(data, <<255, 216, 255>>)

  defp inline_image?(_), do: false

  defp valid_header?(data, header) when byte_size(data) <= 4 * 1024 * 1024 do
    size = byte_size(header)

    case Base.decode64(data) do
      {:ok, <<^header::binary-size(size), _, _::binary>>} -> true
      _ -> false
    end
  end

  defp valid_header?(_, _), do: false

  defp handle_ocr(conn, api_key, params) do
    case Gateway.extract_text(api_key, params, request_ip: RequestHelpers.client_ip(conn)) do
      {:ok, result} ->
        json(conn, result)

      {:error, _} when is_map_key(conn.assigns, :mobile) ->
        conn |> put_status(502) |> json(%{error: %{message: "OCR request failed."}})

      {:error, "No OCR model" <> _ = reason} ->
        conn
        |> put_status(400)
        |> json(%{error: %{message: reason, type: "invalid_request_error"}})

      {:error, %BackplaneError{} = error} ->
        conn
        |> put_status(RequestHelpers.backplane_error_status(error))
        |> json(RequestHelpers.backplane_error_body(:openai, error))

      {:error, "API key does not have" <> _ = reason} ->
        conn
        |> put_status(403)
        |> json(%{error: %{message: reason, type: "permission_error"}})

      {:error, reason} ->
        Logger.error("OCR API error: #{inspect(reason)}")

        conn
        |> put_status(500)
        |> json(%{error: %{message: "An internal error occurred.", type: "server_error"}})
    end
  end
end
