defmodule GsmlgAppAdmin.AI.BackplaneStreamTest do
  use ExUnit.Case, async: true

  alias GsmlgAppAdmin.AI.BackplaneStream

  test "CRLF, comments, multi-line JSON and split UTF-8 survive every chunk boundary" do
    payload =
      ": ping\r\n\r\nid: 1\r\ndata: {\"text\":\r\ndata: \"世界\"}\r\n\r\ndata: [DONE]\r\n\r\n"

    callback = fn frame, decoded -> send(self(), {frame, decoded}) end

    state =
      for <<byte <- payload>>, reduce: %BackplaneStream{} do
        stream -> BackplaneStream.feed(stream, <<byte>>, :openai, callback)
      end

    assert {:ok, %{}} = BackplaneStream.finish({:ok, state})
    assert_received {"id: 1\r\ndata: {\"text\":\r\ndata: \"世界\"}\n\n", %{"text" => "世界"}}
    assert_received {"data: [DONE]\n\n", %{}}
    refute_received {_, _}
  end

  test "bad JSON, errors and a terminator from the wrong protocol never complete successfully" do
    for frame <- ["data: {broken", "event: error\ndata: {}", "data: [DONE]"] do
      state =
        BackplaneStream.feed("", frame <> "\n\n", :anthropic, fn _, _ ->
          flunk("invalid frame relayed")
        end)

      assert {:error, _} = BackplaneStream.finish({:ok, state})
    end
  end
end
