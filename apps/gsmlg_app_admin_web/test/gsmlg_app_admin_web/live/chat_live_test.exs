defmodule GsmlgAppAdminWeb.ChatLiveTest do
  @moduledoc "LiveView regressions for Backplane model IDs and in-flight chat responses."

  use GsmlgAppAdminWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ecto.UUID
  alias GsmlgAppAdmin.Accounts.User
  alias GsmlgAppAdmin.AI

  @password "ChatTestPassword123!"

  setup %{conn: conn} do
    observer = self()
    original = Application.fetch_env!(:gsmlg_app_admin, :backplane)
    on_exit(fn -> Application.put_env(:gsmlg_app_admin, :backplane, original) end)

    Application.put_env(:gsmlg_app_admin, :backplane,
      server_url: "http://backplane.test",
      req_opts: [plug: &backplane(&1, observer)]
    )

    {:ok, user} =
      User
      |> Ash.Changeset.for_create(:admin_create, %{
        email: "chat-#{System.unique_integer([:positive])}@example.com",
        password: @password
      })
      |> Ash.create(authorize?: false)

    {:ok, first} = AI.create_conversation(%{title: "First chat", user_id: user.id})
    {:ok, second} = AI.create_conversation(%{title: "Second chat", user_id: user.id})

    {:ok, view, _html} =
      conn
      |> init_test_session(%{})
      |> post("/auth/user/default/sign_in", %{
        "user" => %{"email" => to_string(user.email), "password" => @password}
      })
      |> recycle()
      |> live("/chat/#{first.id}")

    {:ok, view: view, first: first.id, second: second.id}
  end

  defp backplane(%{request_path: "/v1/models"} = conn, _observer) do
    Req.Test.json(conn, %{data: [%{id: "default"}, %{id: "qwen3:8b"}, %{id: "8b"}]})
  end

  # Hold each real async LiveView task until the test has switched conversations.
  defp backplane(%{request_path: "/v1/chat/completions"} = conn, observer) do
    send(observer, {:request, self(), conn.body_params})

    receive do
      :timeout ->
        Req.Test.transport_error(conn, :timeout)

      {:answer, answer} ->
        event = Jason.encode!(%{choices: [%{delta: %{content: answer}}]})
        Req.Test.text(conn, "data: #{event}\n\ndata: [DONE]\n\n")
    after
      5_000 -> Req.Test.transport_error(conn, :timeout)
    end
  end

  test "parallel replies retain their conversation and original model", %{
    view: view,
    first: first,
    second: second
  } do
    render_change(view, "select_provider", %{provider_model: "qwen3:8b"})
    assert_push_event(view, "save_provider_selection", %{provider_model: "qwen3:8b"})

    render_hook(view, "send_message", %{message: "Question A"})
    assert_receive {:request, task_a, %{"model" => "qwen3:8b"}}, 2_000

    render_change(view, "select_provider", %{provider_model: "default"})
    send(view.pid, {:stream_chunk, first, make_ref(), {:content, "Stale text"}})
    assert has_element?(view, "#streaming-message-#{first}", "qwen3:8b")
    refute render(view) =~ "Stale text"
    render_hook(view, "send_message", %{message: "Duplicate"})
    render_patch(view, "/chat/#{second}")
    refute has_element?(view, "#streaming-message-#{first}")

    render_hook(view, "send_message", %{message: "Question B"})
    assert_receive {:request, task_b, %{"model" => "default"}}, 2_000

    send(task_b, {:answer, "Answer B"})
    assert_push_event(view, "stream_end", %{content: "Answer B"}, 2_000)
    send(task_a, {:answer, "Answer A"})
    html = render_async(view, 2_000)
    assert html =~ "Answer B"
    refute html =~ "Answer A"
    refute_push_event(view, "stream_chunk", %{content: "Answer A"}, 0)
    refute_push_event(view, "stream_end", %{content: "Answer A"}, 0)

    assert_reply(first, "Question A", "Answer A", "qwen3:8b")
    assert_reply(second, "Question B", "Answer B", "default")
    assert render_patch(view, "/chat/#{first}") =~ "Answer A"
  end

  test "starting a new chat leaves an earlier reply in its original thread", %{
    view: view,
    first: first
  } do
    render_hook(view, "send_message", %{message: "Old question"})
    assert_receive {:request, task, _}, 2_000
    view |> element("button[phx-click=new_conversation]") |> render_click()
    assert_patch(view, "/chat")

    send(task, {:answer, "Old answer"})
    html = render_async(view, 2_000)
    refute html =~ "Old question"
    refute html =~ "Old answer"
    refute has_element?(view, "#message-textarea[disabled]")
    assert_reply(first, "Old question", "Old answer", "default")

    render_hook(view, "send_message", %{message: "New question"})
    assert "/chat/" <> new_id = assert_patch(view)
    refute first == new_id
    assert_receive {:request, new_task, %{"messages" => [%{"content" => "New question"}]}}, 2_000
    send(new_task, {:answer, "New answer"})
    assert render_async(view, 2_000) =~ "New answer"
    assert_reply(new_id, "New question", "New answer", "default")
  end

  test "deleting a background thread cancels its reply and keeps the active chat", %{
    view: view,
    first: first,
    second: second
  } do
    render_hook(view, "send_message", %{message: "In flight"})
    assert_receive {:request, task, _}, 2_000
    monitor = Process.monitor(task)
    render_patch(view, "/chat/#{second}")

    delete_chat(view, first)
    assert_receive {:DOWN, ^monitor, :process, ^task, _}, 2_000
    assert {:error, :not_found} = AI.get_conversation_with_messages(first)
    assert has_element?(view, "h1", "Second chat")

    delete_chat(view, second)
    assert_patch(view, "/chat")
    assert {:error, :not_found} = AI.get_conversation_with_messages(second)
    assert has_element?(view, "h1", "AI Chat")
  end

  test "an upstream failure allows a retry without creating an assistant message", %{
    view: view,
    first: first
  } do
    render_hook(view, "send_message", %{message: "First attempt"})
    assert_receive {:request, task, _}, 2_000
    send(task, :timeout)
    render_async(view, 2_000)
    refute has_element?(view, "#streaming-message-#{first}")
    assert {:ok, %{messages: [%{role: :user}]}} = AI.get_conversation_with_messages(first)

    render_hook(view, "send_message", %{message: "Retry"})
    assert_receive {:request, next_task, _}, 2_000
    send(next_task, {:answer, "Retry succeeded"})
    assert render_async(view, 2_000) =~ "Retry succeeded"
  end

  test "restore gives full model IDs priority and migrates legacy UUID prefixes", %{view: view} do
    render_hook(view, "restore_provider_selection", %{provider_model: "qwen3:8b"})
    assert has_element?(view, "#chat-provider-model-header option[value='qwen3:8b'][selected]")

    render_change(view, "select_provider", %{provider_model: "default"})

    render_hook(view, "restore_provider_selection", %{
      provider_model: "#{UUID.generate()}:qwen3:8b"
    })

    assert has_element?(view, "#chat-provider-model-header option[value='qwen3:8b'][selected]")

    render_hook(view, "restore_provider_selection", %{provider_model: "unknown:8b"})
    assert has_element?(view, "#chat-provider-model-header option[value='qwen3:8b'][selected]")
  end

  defp delete_chat(view, id) do
    view
    |> element("button[phx-click=delete_conversation][phx-value-id='#{id}']")
    |> render_click()
  end

  defp assert_reply(id, question, answer, model) do
    {:ok, conversation} = AI.get_conversation_with_messages(id)

    assert [%{content: ^question, role: :user}, %{content: ^answer, role: :assistant} = reply] =
             Enum.sort_by(conversation.messages, & &1.created_at, DateTime)

    assert reply.metadata["model"] == model
  end
end
