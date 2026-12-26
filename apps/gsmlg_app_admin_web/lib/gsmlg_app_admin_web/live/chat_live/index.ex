defmodule GsmlgAppAdminWeb.ChatLive.Index do
  @moduledoc """
  LiveView for AI chat interface with streaming support.
  """

  use GsmlgAppAdminWeb, :live_view

  alias Ecto.UUID
  alias GsmlgAppAdmin.AI
  alias GsmlgAppAdmin.AI.Client

  @impl true
  def mount(_params, _session, socket) do
    models = load_backplane_models()

    # current_user is already loaded by AshAuthentication.Phoenix.LiveSession on_mount
    current_user = socket.assigns[:current_user]

    selected_model = first_model_id(models)

    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:page_title, "AI Chat")
      |> assign(:models, models)
      |> assign(:selected_model, selected_model)
      |> assign(:conversations, [])
      |> assign(:current_conversation, nil)
      |> assign(:messages, [])
      |> assign(:input, "")
      |> put_private(:chat_replies, %{})
      |> assign(:reply, nil)
      |> assign(:editing_conversation, nil)
      |> assign(:edit_title, "")

    {:ok, load_conversations(socket)}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "AI Chat")
    |> assign(:current_conversation, nil)
    |> assign(:messages, [])
    |> assign(:reply, nil)
    |> clear_input()
  end

  defp apply_action(socket, :conversation, %{"id" => id}) do
    user_id = socket.assigns.current_user.id

    case AI.get_conversation_with_messages(id) do
      {:ok, %{user_id: ^user_id} = conversation} ->
        socket
        |> assign(:current_conversation, conversation)
        |> assign(:messages, conversation.messages || [])
        |> assign(:page_title, conversation.title)
        |> assign(:reply, socket.private.chat_replies[conversation.id])
        |> clear_input()

      _ ->
        socket
        |> put_flash(:error, "Conversation not found")
        |> push_navigate(to: ~p"/chat")
    end
  end

  @impl true
  def handle_event("select_provider", %{"provider_model" => provider_model}, socket) do
    {:noreply, select_model(socket, provider_model)}
  end

  @impl true
  def handle_event("restore_provider_selection", params, socket) do
    saved = params["provider_model"] || params["provider_id"]
    model = restore_model(saved, socket.assigns.models)
    {:noreply, select_model(socket, model)}
  end

  @impl true
  def handle_event("update_input", %{"message" => message}, socket) do
    {:noreply, assign(socket, :input, message)}
  end

  @impl true
  def handle_event("send_message", %{"message" => message}, socket) do
    cond do
      socket.assigns.reply != nil or String.trim(message) == "" ->
        {:noreply, socket}

      is_nil(socket.assigns.current_user) ->
        {:noreply, put_flash(socket, :error, "Please log in to send messages")}

      is_nil(socket.assigns.selected_model) ->
        {:noreply, put_flash(socket, :error, "No Backplane model selected")}

      true ->
        case ensure_conversation(socket) do
          {:ok, socket} ->
            send_user_message(socket, message)

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, "Failed to create conversation")}
        end
    end
  end

  @impl true
  def handle_event("new_conversation", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/chat")}
  end

  @impl true
  def handle_event("delete_conversation", %{"id" => id}, socket) do
    user_id = socket.assigns.current_user.id

    with {:ok, %{user_id: ^user_id} = conversation} <- AI.get_conversation_with_messages(id),
         :ok <- Ash.destroy(conversation) do
      socket =
        socket
        |> cancel_reply(conversation.id)
        |> load_conversations()
        |> put_flash(:info, "Conversation deleted")

      if current_conversation?(socket, conversation.id) do
        {:noreply, push_patch(socket, to: ~p"/chat")}
      else
        {:noreply, socket}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, "Failed to delete conversation")}
    end
  end

  @impl true
  def handle_event("edit_conversation_title", %{"id" => id}, socket) do
    conversation = Enum.find(socket.assigns.conversations, &(to_string(&1.id) == id))

    socket =
      socket
      |> assign(:editing_conversation, conversation)
      |> assign(:edit_title, (conversation && conversation.title) || "")

    {:noreply, socket}
  end

  @impl true
  def handle_event("update_edit_title", %{"title" => title}, socket) do
    {:noreply, assign(socket, :edit_title, title)}
  end

  @impl true
  def handle_event("save_conversation_title", _params, socket) do
    conversation = socket.assigns.editing_conversation
    new_title = String.trim(socket.assigns.edit_title)

    socket =
      if conversation && new_title != "" do
        case AI.update_conversation(conversation, %{title: new_title}) do
          {:ok, updated_conversation} ->
            # Update current_conversation if it's the one being edited
            socket =
              if current_conversation?(socket, updated_conversation.id) do
                assign(socket, :current_conversation, updated_conversation)
              else
                socket
              end

            socket
            |> assign(:editing_conversation, nil)
            |> assign(:edit_title, "")
            |> load_conversations()
            |> put_flash(:info, "Conversation title updated")

          {:error, _} ->
            socket
            |> put_flash(:error, "Failed to update conversation title")
        end
      else
        socket
        |> assign(:editing_conversation, nil)
        |> assign(:edit_title, "")
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel_edit_title", _params, socket) do
    socket =
      socket
      |> assign(:editing_conversation, nil)
      |> assign(:edit_title, "")

    {:noreply, socket}
  end

  # Private helper functions

  defp ensure_conversation(socket) do
    case socket.assigns.current_conversation do
      nil -> create_conversation(socket)
      _conversation -> {:ok, socket}
    end
  end

  defp create_conversation(socket) do
    attrs = %{title: "New Chat", user_id: socket.assigns.current_user.id, model_params: %{}}

    case AI.create_conversation(attrs) do
      {:ok, conversation} ->
        socket =
          socket
          |> assign(:current_conversation, conversation)
          |> load_conversations()
          |> push_patch(to: ~p"/chat/#{conversation.id}")

        {:ok, socket}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp clear_input(socket) do
    socket
    |> assign(:input, "")
    |> push_event("clear_input", %{})
  end

  defp send_user_message(socket, content) do
    id = socket.assigns.current_conversation.id

    case AI.add_message(id, %{role: :user, content: content}) do
      {:ok, message} ->
        socket =
          socket
          |> clear_input()
          |> update(:messages, &(&1 ++ [message]))
          |> start_reply(id)

        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save message")}
    end
  end

  # Keep background replies private. Only the current conversation drives the rendered reply.
  defp start_reply(socket, id) do
    request = %{
      model: socket.assigns.selected_model,
      system: nil,
      messages: Enum.map(socket.assigns.messages, &format_message_for_api/1),
      stream: true,
      params: %{}
    }

    ref = make_ref()
    parent = self()

    reply = %{
      ref: ref,
      model: request.model,
      started_at: System.monotonic_time(:millisecond),
      token_count: 0,
      content: "",
      thinking: ""
    }

    socket
    |> put_reply(id, reply)
    |> push_event("stream_start", %{})
    |> start_async({:chat, id, ref}, fn ->
      callback = fn chunk -> send(parent, {:stream_chunk, id, ref, chunk}) end
      Client.stream_with_callback(request, callback, api_format: :openai)
    end)
  end

  @impl true
  def handle_info({:stream_chunk, id, ref, {field, chunk}}, socket)
      when field in [:content, :thinking] do
    case socket.private.chat_replies[id] do
      %{ref: ^ref} = reply ->
        tokens = max(1, div(String.length(chunk), 4))

        reply =
          reply
          |> Map.update!(field, &(&1 <> chunk))
          |> Map.update!(:token_count, &(&1 + tokens))

        socket = put_reply(socket, id, reply)

        if field == :content and current_conversation?(socket, id) do
          {:noreply, push_event(socket, "stream_chunk", %{content: reply.content})}
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_async({:chat, id, ref}, result, socket) do
    case socket.private.chat_replies[id] do
      %{ref: ^ref} = reply ->
        socket = put_reply(socket, id, nil)
        {:noreply, finish_reply(socket, id, reply, result)}

      _ ->
        {:noreply, socket}
    end
  end

  defp current_conversation?(socket, id) do
    match?(%{id: ^id}, socket.assigns.current_conversation)
  end

  defp put_reply(socket, id, reply) do
    replies = socket.private.chat_replies
    replies = if reply, do: Map.put(replies, id, reply), else: Map.delete(replies, id)
    socket = put_private(socket, :chat_replies, replies)

    if current_conversation?(socket, id), do: assign(socket, :reply, reply), else: socket
  end

  defp cancel_reply(socket, id) do
    case socket.private.chat_replies[id] do
      nil ->
        socket

      %{ref: ref} ->
        socket
        |> cancel_async({:chat, id, ref})
        |> put_reply(id, nil)
    end
  end

  defp finish_reply(socket, id, reply, {:ok, {:ok, _}}) do
    if String.trim(reply.content) == "" and String.trim(reply.thinking) == "" do
      reply_error(socket, id, "No response received from AI provider")
    else
      save_assistant_response(socket, id, reply)
    end
  end

  defp finish_reply(socket, id, _reply, _failure) do
    reply_error(socket, id, "Failed to receive AI response")
  end

  defp reply_error(socket, id, message) do
    if current_conversation?(socket, id), do: put_flash(socket, :error, message), else: socket
  end

  defp save_assistant_response(socket, id, reply) do
    elapsed_ms = System.monotonic_time(:millisecond) - reply.started_at
    duration_seconds = max(1, elapsed_ms) / 1000

    {thinking, answer} =
      if reply.thinking != "" do
        {reply.thinking, reply.content}
      else
        parse_thinking_content(reply.content)
      end

    content =
      if thinking && thinking != "" do
        "<think>#{thinking}</think>\n\n#{answer}"
      else
        reply.content
      end

    attrs = %{
      role: :assistant,
      content: content,
      metadata: %{
        model: reply.model,
        provider: "Backplane",
        thinking: thinking,
        answer: answer,
        tokens: reply.token_count,
        duration_seconds: Float.round(duration_seconds, 2),
        tokens_per_second: Float.round(reply.token_count / duration_seconds, 1)
      }
    }

    case AI.add_message(id, attrs) do
      {:ok, assistant_message} ->
        if current_conversation?(socket, id) do
          socket
          |> update(:messages, &(&1 ++ [assistant_message]))
          |> push_event("stream_end", %{content: answer})
        else
          socket
        end

      {:error, _reason} ->
        reply_error(socket, id, "Failed to save assistant response")
    end
  end

  defp load_conversations(socket) do
    case socket.assigns.current_user do
      nil ->
        socket

      user ->
        {:ok, conversations} = AI.list_conversations(user.id)
        assign(socket, :conversations, conversations)
    end
  end

  defp format_message_for_api(message) do
    %{
      role: message.role,
      content: message.content
    }
  end

  # Parse thinking content from AI response
  # Supports <think>...</think> tags used by models like DeepSeek
  defp parse_thinking_content(content) when is_binary(content) do
    # Try to match <think>...</think> pattern (case insensitive)
    case Regex.run(~r/<think>(.*?)<\/think>/is, content) do
      [full_match, thinking] ->
        # Remove the thinking block from content to get the answer
        answer = String.replace(content, full_match, "") |> String.trim()
        {String.trim(thinking), answer}

      nil ->
        # No thinking tags found, return empty thinking and full content as answer
        {nil, content}
    end
  end

  defp parse_thinking_content(nil), do: {nil, nil}

  # Get thinking and answer from message metadata or parse from content
  # Handles both atom keys (newly created) and string keys (loaded from DB)
  defp get_message_thinking(message) do
    metadata = message.metadata || %{}
    thinking = metadata[:thinking] || metadata["thinking"]

    if is_binary(thinking) and thinking != "", do: thinking, else: nil
  end

  defp get_message_answer(message) do
    metadata = message.metadata || %{}
    answer = metadata[:answer] || metadata["answer"]

    if is_binary(answer) and answer != "", do: answer, else: message.content
  end

  # Get response stats from message metadata
  # Handles both atom keys (newly created) and string keys (loaded from DB)
  defp get_message_stats(message) do
    metadata = message.metadata || %{}

    # Try both atom and string keys for tokens_per_second
    tps = metadata[:tokens_per_second] || metadata["tokens_per_second"]

    if is_number(tps) do
      tokens = metadata[:tokens] || metadata["tokens"] || 0
      duration = metadata[:duration_seconds] || metadata["duration_seconds"] || 0
      %{tokens_per_second: tps, tokens: tokens, duration: duration}
    else
      nil
    end
  end

  # Get the sender name for a message (user's name or model name)
  # Handles both atom keys (newly created) and string keys (loaded from DB)
  defp get_message_sender(message) do
    case message.role do
      :user ->
        "You"

      :assistant ->
        # Try to get model name from metadata, fallback to "Assistant"
        metadata = message.metadata || %{}
        model = metadata[:model] || metadata["model"]

        if is_binary(model) and model != "", do: model, else: "Assistant"

      :system ->
        "System"
    end
  end

  # Calculate streaming speed (tokens per second)
  defp get_streaming_speed(token_count, start_time)
       when is_integer(start_time) and token_count > 0 do
    elapsed_ms = System.monotonic_time(:millisecond) - start_time
    elapsed_seconds = max(elapsed_ms, 100) / 1000

    Float.round(token_count / elapsed_seconds, 1)
  end

  defp get_streaming_speed(_token_count, _start_time), do: nil

  defp load_backplane_models do
    case Client.list_models() do
      {:ok, %{"data" => models}} when is_list(models) ->
        Enum.flat_map(models, &normalize_model/1)

      {:ok, %{data: models}} when is_list(models) ->
        Enum.flat_map(models, &normalize_model/1)

      _ ->
        []
    end
  end

  defp normalize_model(model) do
    case model["id"] || model[:id] do
      id when is_binary(id) and id != "" ->
        [%{id: id, owned_by: model["owned_by"] || model[:owned_by]}]

      _ ->
        []
    end
  end

  defp first_model_id([model | _]), do: model.id
  defp first_model_id([]), do: nil

  defp select_model(socket, model) do
    if Enum.any?(socket.assigns.models, &(&1.id == model)) do
      socket
      |> assign(:selected_model, model)
      |> push_event("save_provider_selection", %{provider_model: model})
    else
      socket
    end
  end

  # Older storage used a provider UUID followed by a colon and the full model ID.
  defp restore_model(saved, models) when is_binary(saved) do
    with false <- Enum.any?(models, &(&1.id == saved)),
         [provider_id, model] when byte_size(provider_id) == 36 <-
           String.split(saved, ":", parts: 2),
         {:ok, _uuid} <- UUID.cast(provider_id) do
      model
    else
      _ -> saved
    end
  end

  defp restore_model(_saved, _models), do: nil
end
