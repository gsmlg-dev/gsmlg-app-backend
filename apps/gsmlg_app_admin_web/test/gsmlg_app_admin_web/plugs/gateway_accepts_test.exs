defmodule GsmlgAppAdminWeb.Plugs.GatewayAcceptsTest do
  use ExUnit.Case, async: true

  alias GsmlgAppAdminWeb.Plugs.GatewayAccepts
  alias Phoenix.Controller
  alias Phoenix.NotAcceptableError
  alias Plug.Conn
  alias Plug.Test

  test "SSE is negotiated only on streaming generation requests, preserving JSON for errors" do
    for endpoint <- ~w(chat/completions messages responses) do
      for accept <- ["text/event-stream", "text/event-stream;q=0.8", "application/json", "*/*"] do
        assert Controller.get_format(negotiate(endpoint, true, accept)) == "json"
      end

      assert_raise NotAcceptableError, fn -> negotiate(endpoint, false, "text/event-stream") end

      assert_raise NotAcceptableError, fn ->
        negotiate(endpoint, true, "text/event-stream;q=0")
      end

      assert_raise NotAcceptableError, fn -> negotiate(endpoint, true, "text/html") end
    end

    assert_raise NotAcceptableError, fn -> negotiate("embeddings", true, "text/event-stream") end
  end

  defp negotiate(endpoint, stream?, accept) do
    Test.conn(:post, "/api/v1/" <> endpoint, %{"stream" => stream?})
    |> Conn.fetch_query_params()
    |> Conn.put_req_header("accept", accept)
    |> GatewayAccepts.call([])
  end
end
