defmodule GsmlgAppWeb.AppsPrivacyController do
  use GsmlgAppWeb, :app_privacy_controller

  alias GsmlgAppWeb.AppsPrivacyHTML

  @doc "Renders the app's privacy page when one is available."
  @spec privacy(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def privacy(conn, %{"app_label" => label}) do
    if AppsPrivacyHTML.available?(label) do
      render(conn, "#{label}.html")
    else
      conn |> put_status(:not_found) |> html("Not Found")
    end
  end
end
