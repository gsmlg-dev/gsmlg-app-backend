defmodule GsmlgAppAdminWeb.ApiUsageTest do
  use GsmlgAppAdminWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias GsmlgAppAdmin.Accounts
  alias GsmlgAppAdmin.AI.ApiUsageLog
  alias GsmlgAppAdmin.Repo

  test "the 24-hour summary includes all 101 requests but details stop at the latest 100", %{
    conn: conn
  } do
    now = DateTime.utc_now()
    key_id = Ecto.UUID.generate()

    attrs = %{
      api_key_id: key_id,
      endpoint_type: :chat,
      model: "chat-model",
      status: :success,
      total_tokens: 5,
      prompt_tokens: 2,
      completion_tokens: 3
    }

    logs =
      for hours <- [25, 23 | List.duplicate(1, 98)] do
        Map.merge(attrs, %{id: Ecto.UUID.generate(), created_at: DateTime.add(now, -hours, :hour)})
      end

    # The 25-hour entry is outside both lists. The 23-hour entry belongs only to the summary.
    assert {100, _} = Repo.insert_all(ApiUsageLog, logs)

    {:ok, zero} =
      ApiUsageLog.create(%{
        attrs
        | total_tokens: 0,
          prompt_tokens: 0,
          completion_tokens: 0,
          status: :rate_limited
      })

    {:ok, unknown} =
      ApiUsageLog.create(%{
        attrs
        | endpoint_type: :image,
          model: "image-model",
          status: :error,
          total_tokens: nil,
          prompt_tokens: nil,
          completion_tokens: nil
      })

    summary = ApiUsageLog.summary_24h()
    assert summary.total_requests == 101
    assert summary.reported_requests == 100
    assert summary.total_tokens == 495
    assert summary.total_prompt_tokens == 198
    assert summary.total_completion_tokens == 297
    assert summary.success_count == 99
    assert summary.error_count == 1
    assert summary.rate_limited_count == 1
    assert summary.by_endpoint == %{chat: 100, image: 1}
    assert summary.by_model == %{"chat-model" => 100, "image-model" => 1}

    {:ok, view, html} = conn |> sign_in() |> live("/ai-provider/usage")
    assert html =~ "Last 24 hours"
    assert has_element?(view, "#usage-requests", "101")
    assert has_element?(view, "#usage-tokens", "495")
    assert html =~ "100 of 101 requests reported totals"
    assert has_element?(view, "#usage-logs tbody tr:nth-child(100)")
    refute has_element?(view, "#usage-logs tbody tr:nth-child(101)")
    refute has_element?(view, "#log-#{Enum.at(logs, 1).id}")
    assert has_element?(view, "#log-#{zero.id} .token-total", "0")
    assert has_element?(view, "#log-#{unknown.id} .token-total", "Unknown")
  end

  test "a window with no reported totals does not show zero tokens", %{conn: conn} do
    {:ok, _log} =
      ApiUsageLog.create(%{
        api_key_id: Ecto.UUID.generate(),
        endpoint_type: :chat,
        model: "chat-model",
        status: :success,
        prompt_tokens: nil,
        completion_tokens: nil,
        total_tokens: nil
      })

    {:ok, view, _html} = conn |> sign_in() |> live("/ai-provider/usage")
    assert has_element?(view, "#usage-tokens", "Unknown")
  end

  defp sign_in(conn) do
    password = :crypto.strong_rand_bytes(24) |> Base.url_encode64()
    email = "usage-#{System.unique_integer([:positive])}@example.test"
    {:ok, _user} = Accounts.create_user(%{email: email, password: password, is_admin: true})

    conn
    |> init_test_session(%{})
    |> post("/auth/user/default/sign_in", %{
      "user" => %{"email" => email, "password" => password}
    })
    |> recycle()
  end
end
