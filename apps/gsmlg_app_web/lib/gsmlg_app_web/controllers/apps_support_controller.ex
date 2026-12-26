defmodule GsmlgAppWeb.AppsSupportController do
  use GsmlgAppWeb, :app_support_controller

  alias GsmlgAppWeb.AppsSupportHTML

  @doc "Renders the app's support page when one is available."
  @spec support(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def support(conn, %{"app_label" => label}) do
    if AppsSupportHTML.available?(label) do
      render(conn, "#{label}.html")
    else
      redirect(conn, to: ~p"/support")
    end
  end
end
