defmodule GsmlgAppAdminWeb.AppsManagementFormTest do
  use GsmlgAppAdminWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GsmlgAppAdmin.Accounts
  alias GsmlgAppAdmin.Apps

  @app %{
    "name" => "Catalog Test",
    "label" => "catalog_test",
    "short_description" => "Test app",
    "icon_path" => "/images/catalog.png",
    "platforms" => ["ios"],
    "category" => "utility"
  }

  setup %{conn: conn} do
    password = :crypto.strong_rand_bytes(24) |> Base.url_encode64()
    email = "catalog-#{System.unique_integer([:positive])}@example.test"
    {:ok, _user} = Accounts.create_user(%{email: email, password: password, is_admin: true})

    conn =
      conn
      |> init_test_session(%{})
      |> post("/auth/user/default/sign_in", %{
        "user" => %{"email" => email, "password" => password}
      })
      |> recycle()

    {:ok, conn: conn}
  end

  test "create rolls back a valid first link and allows correcting the failed row", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/apps/new")

    links = %{
      "10" => %{"store_type" => "other", "url" => "ftp://bad.test"},
      "2" => %{"store_type" => "appstore", "url" => "https://first.test"}
    }

    render_submit(view, "save", %{"app" => @app, "store_links" => links})
    assert has_element?(view, "#store-link-error", "Store link 2 is invalid")
    assert has_element?(view, "#store-link-url-1[value='ftp://bad.test']")
    assert has_element?(view, "#app-name[value='Catalog Test']")
    assert {:error, :not_found} = Apps.get_app_by_label(@app["label"])

    fixed = put_in(links, ["10", "url"], "https://second.test")
    render_submit(view, "save", %{"app" => @app, "store_links" => fixed})
    assert_redirect(view, "/apps")

    assert {:ok, app} = Apps.get_app_by_label(@app["label"])
    assert [{0, "https://first.test"}, {1, "https://second.test"}] = link_order(app)
  end

  test "edit restores original metadata and link IDs on failure, then saves in order", %{
    conn: conn
  } do
    {:ok, app} = Apps.create_app(@app)
    {:ok, second} = add_link(app, 1, "https://old-second.test")
    {:ok, first} = add_link(app, 0, "https://old-first.test")
    {:ok, view, _html} = live(conn, "/apps/#{app.id}/edit")
    assert has_element?(view, "#store-link-url-0[value='https://old-first.test']")

    changed = Map.put(@app, "name", "Changed app")

    links = %{
      "0" => %{"store_type" => "appstore", "url" => "https://new-first.test"},
      "1" => %{"store_type" => "other", "url" => "ftp://bad.test"}
    }

    render_submit(view, "save", %{"app" => changed, "store_links" => links})
    assert has_element?(view, "#store-link-error", "Store link 2 is invalid")
    unchanged = Apps.get_app_with_store_links!(app.id)
    assert unchanged.name == app.name
    assert Enum.map(unchanged.store_links, & &1.id) == [first.id, second.id]

    fixed = put_in(links, ["1", "url"], "https://new-second.test")
    render_submit(view, "save", %{"app" => changed, "store_links" => fixed})
    assert_redirect(view, "/apps")
    updated = Apps.get_app_with_store_links!(app.id)
    assert updated.name == changed["name"]
    assert [{0, "https://new-first.test"}, {1, "https://new-second.test"}] = link_order(updated)
  end

  test "a duplicate label renders a form error and leaves existing links intact", %{conn: conn} do
    {:ok, app} = Apps.create_app(@app)
    {:ok, link} = add_link(app, 0, "https://existing.test")
    {:ok, view, _html} = live(conn, "/apps/new")

    render_submit(view, "save", %{"app" => @app})
    assert has_element?(view, "#app-label.input-error")
    assert [kept] = Apps.get_app_with_store_links!(app.id).store_links
    assert kept.id == link.id
  end

  test "invalid input leaves links intact and removing every row clears them", %{
    conn: conn
  } do
    {:ok, app} = Apps.create_app(@app)
    {:ok, link} = add_link(app, 0, "https://existing.test")
    {:ok, view, _html} = live(conn, "/apps/#{app.id}/edit")

    render_submit(view, "save", %{"app" => Map.put(@app, "label", "invalid label")})
    assert has_element?(view, "#app-label.input-error")
    assert [kept] = Apps.get_app_with_store_links!(app.id).store_links
    assert kept.id == link.id

    render_submit(view, "save", %{"app" => @app, "store_links" => "bad data"})
    assert has_element?(view, "#store-link-error", "Invalid store link data")
    assert [kept] = Apps.get_app_with_store_links!(app.id).store_links
    assert kept.id == link.id

    render_click(view, "remove_store_link", %{"index" => "0"})
    render_submit(view, "save", %{"app" => @app})
    assert_redirect(view, "/apps")
    assert Apps.get_app_with_store_links!(app.id).store_links == []
  end

  defp add_link(app, index, url) do
    Apps.create_store_link(%{app_id: app.id, display_order: index, store_type: :other, url: url})
  end

  defp link_order(app), do: Enum.map(app.store_links, &{&1.display_order, &1.url})
end
