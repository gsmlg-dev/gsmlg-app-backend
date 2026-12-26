defmodule GsmlgAppWeb.AppsPagesTest do
  use GsmlgAppWeb.ConnCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias GsmlgAppWeb.AppComponents

  @labels ~w(geoip_lookup whois_lookup simple_mirror yellowdog_dns semaphore_client)

  test "published support and privacy URLs still render for every existing app", %{conn: conn} do
    for label <- @labels do
      assert html_response(get(conn, ~p"/apps-support/app/#{label}"), 200)
      assert html_response(get(conn, ~p"/apps-privacy/app/#{label}"), 200)
    end
  end

  test "unknown support URLs redirect to general support and missing policies return 404", %{
    conn: conn
  } do
    assert redirected_to(get(conn, ~p"/apps-support/app/new_app")) == ~p"/support"
    assert html_response(get(conn, ~p"/support"), 200)
    assert html_response(get(conn, ~p"/apps-privacy/app/new_app"), 404) == "Not Found"
  end

  test "both menus and inline actions keep the original links for published pages" do
    for links <- card_links("geoip_lookup") do
      assert Enum.count(links, &(&1 == "/apps-support/app/geoip_lookup")) == 2
      assert Enum.count(links, &(&1 == "/apps-privacy/app/geoip_lookup")) == 2
    end
  end

  test "cards without dedicated pages only link to general support" do
    for links <- card_links("new_app") do
      assert links == ["/support", "/support"]
    end
  end

  defp card_links(label) do
    app = %{
      label: label,
      name: "Example",
      icon_path: "/images/example.png",
      category: "utility",
      short_description: "An app",
      long_description: nil,
      platforms: ["ios"],
      store_links: []
    }

    cached = render_component(&AppComponents.cached_app_card/1, app: app)

    enhanced =
      render_component(&AppComponents.enhanced_app_section/1,
        app_label: label,
        name: app.name,
        icon_path: app.icon_path,
        description: []
      )

    Enum.map([cached, enhanced], fn html ->
      html |> Floki.parse_fragment!() |> Floki.attribute("a", "href")
    end)
  end
end
