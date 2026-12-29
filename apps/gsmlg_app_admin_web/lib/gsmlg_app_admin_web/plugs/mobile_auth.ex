defmodule GsmlgAppAdminWeb.Plugs.MobileAuth do
  @moduledoc """
  Authenticate a device session without accepting an admin cookie or a static
  gateway key. The account key is resolved on the server and never serialized.
  """
  @behaviour Plug

  import Plug.Conn

  alias GsmlgAppAdmin.Mobile
  alias GsmlgAppAdminWeb.Api.V1.RequestHelpers

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, session} <- Mobile.authenticate(token) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> assign(:mobile, session)
      |> assign(:api_key, session.api_key)
      |> assign(:api_user, session.api_key.user_id)
    else
      {:error, :unavailable} -> reject(conn, 503, "api_error", "Service unavailable.")
      _ -> reject(conn, 401, "authentication_error", "Invalid or expired device session.")
    end
  end

  defp reject(conn, status, type, message) do
    body = RequestHelpers.error_body(RequestHelpers.api_format(conn), type, message)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end
end
