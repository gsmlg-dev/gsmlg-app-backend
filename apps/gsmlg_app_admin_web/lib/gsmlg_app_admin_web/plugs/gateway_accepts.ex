defmodule GsmlgAppAdminWeb.Plugs.GatewayAccepts do
  @moduledoc """
  Negotiates JSON and the streaming AI endpoints' explicit SSE response type.

  Controllers send SSE themselves once the first event arrives. Authentication,
  validation and pre-stream errors retain the JSON format.
  """
  @behaviour Plug

  alias Phoenix.Controller
  alias Plug.Conn
  alias Plug.Conn.Utils

  @stream_paths [~w(api v1 chat completions), ~w(api v1 messages), ~w(api v1 responses)]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Conn{method: "POST", path_info: path, params: %{"stream" => true}} = conn, _opts)
      when path in @stream_paths do
    if accepts_events?(conn),
      do: Controller.put_format(conn, "json"),
      else: Controller.accepts(conn, ["json"])
  end

  def call(conn, _opts), do: Controller.accepts(conn, ["json"])

  defp accepts_events?(conn) do
    conn
    |> Conn.get_req_header("accept")
    |> Enum.flat_map(&Utils.list/1)
    |> Enum.any?(fn value ->
      case Utils.media_type(value) do
        {:ok, "text", "event-stream", params} ->
          case Float.parse(Map.get(params, "q", "1")) do
            {quality, ""} when quality > 0 and quality <= 1 -> true
            _ -> false
          end

        _ ->
          false
      end
    end)
  end
end
