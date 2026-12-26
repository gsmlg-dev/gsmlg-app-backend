defmodule GsmlgAppAdminWeb.Api.AppsControllerTest do
  use GsmlgAppAdminWeb.ConnCase

  alias GsmlgAppAdmin.Apps

  test "public catalog lists only active apps with ordered links without authentication", %{
    conn: conn
  } do
    attrs = %{
      name: "Release catalog",
      label: "release_catalog",
      short_description: "Test application",
      icon_path: "/images/catalog.png",
      platforms: [:ios],
      category: :utility,
      is_active: true
    }

    {:ok, app} = Apps.create_app(attrs)
    {:ok, hidden} = Apps.create_app(%{attrs | label: "hidden_catalog", is_active: false})

    for index <- [1, 0] do
      {:ok, _link} =
        Apps.create_store_link(%{
          app_id: app.id,
          store_type: :other,
          display_order: index,
          url: "https://store.test/#{index}"
        })
    end

    %{"data" => data} = conn |> get("/api/apps") |> json_response(200)
    refute Enum.any?(data, &(&1["label"] == hidden.label))

    assert %{"platforms" => ["ios"], "category" => "utility", "store_links" => links} =
             Enum.find(data, &(&1["label"] == app.label))

    assert Enum.map(links, & &1["url"]) == ["https://store.test/0", "https://store.test/1"]
  end
end
