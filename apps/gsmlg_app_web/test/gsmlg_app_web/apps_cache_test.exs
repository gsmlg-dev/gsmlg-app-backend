defmodule GsmlgAppWeb.AppsCacheTest do
  use ExUnit.Case, async: true

  alias GsmlgAppWeb.AppsCache

  @moduletag :tmp_dir
  @moduletag :capture_log

  @app %{
    name: "New App",
    label: "new_app",
    short_description: "An app",
    long_description: nil,
    icon_path: "/images/new_app.png",
    category: "utility",
    platforms: ["ios"],
    display_order: 1,
    store_links: [%{store_type: "appstore", url: "https://apps.example.org/new_app"}]
  }

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "apps_cache.bin")
    previous = :erlang.term_to_binary([%{@app | label: "old_app"}])
    File.write!(path, previous)
    %{path: path, previous: previous}
  end

  test "an open reader keeps the previous snapshot while a new reader sees all updates", %{
    path: path,
    previous: previous
  } do
    File.open!(path, [:read, :binary], fn reader ->
      assert {:ok, 1} = sync_json(path, %{data: [@app]})
      assert IO.binread(reader, :eof) == previous
      assert AppsCache.load(path) == [@app]
    end)

    assert File.ls!(Path.dirname(path)) == ["apps_cache.bin"]
  end

  test "an explicitly empty active catalog clears the old snapshot", %{path: path} do
    assert {:ok, 0} = sync_json(path, %{data: []})
    assert File.read!(path) == :erlang.term_to_binary([])
  end

  test "invalid responses cannot replace the last valid snapshot", %{
    path: path,
    previous: previous
  } do
    for body <- [
          %{},
          %{data: %{}},
          %{data: [@app, nil]},
          %{data: [@app, @app]},
          %{data: [Map.delete(@app, :name)]},
          %{data: [%{@app | label: " "}]},
          %{data: [%{@app | platforms: "ios"}]},
          %{data: [%{@app | store_links: %{}}]},
          %{data: [%{@app | store_links: [nil]}]},
          %{data: [%{@app | store_links: [%{store_type: "other", url: "javascript:void(0)"}]}]}
        ] do
      assert {:error, _reason} = sync_json(path, body)
      assert File.read!(path) == previous
    end
  end

  test "timeouts and API failures preserve the previous snapshot", %{
    path: path,
    previous: previous
  } do
    assert {:error, _} = sync(path, &Req.Test.transport_error(&1, :timeout))
    assert {:error, _} = sync(path, &Plug.Conn.send_resp(&1, 503, "Unavailable"))
    assert File.read!(path) == previous
  end

  test "failed replacement removes the temporary file", %{tmp_dir: dir} do
    path = Path.join(dir, "destination")
    File.mkdir!(path)
    assert {:error, _} = sync_json(path, %{data: [@app]})
    assert File.dir?(path)
    assert Enum.sort(File.ls!(dir)) == ["apps_cache.bin", "destination"]
  end

  test "unreadable or malformed caches do not crash the catalog", %{path: path} do
    File.rm!(path)
    assert AppsCache.load(path) == []

    for contents <- ["invalid ETF", :erlang.term_to_binary(%{}), :erlang.term_to_binary([%{}])] do
      File.write!(path, contents)
      assert AppsCache.load(path) == []
    end
  end

  defp sync_json(path, body) do
    sync(path, fn conn ->
      assert conn.request_path == "/api/apps"
      Req.Test.json(conn, body)
    end)
  end

  defp sync(path, plug) do
    AppsCache.sync_from_api("https://admin.example.org/",
      cache_path: path,
      req_options: [plug: plug, retry: false]
    )
  end
end
