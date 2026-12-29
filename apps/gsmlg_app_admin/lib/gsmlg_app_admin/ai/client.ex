defmodule GsmlgAppAdmin.AI.Client do
  @moduledoc """
  AI client module backed by the configured Backplane API server.

  Backplane owns provider routing, credential injection, embeddings, and MCP
  tool access. This client only adapts the app's normalized request shape to
  Backplane's OpenAI-compatible and Anthropic-compatible `/v1/*` endpoints.
  """

  alias GsmlgAppAdmin.AI.BackplaneClient
  alias GsmlgAppAdmin.AI.BackplaneError
  alias GsmlgAppAdmin.AI.BackplaneStream

  @doc """
  Sends a chat completion request through Backplane.

  ## Parameters
    - request: Normalized gateway request map.
    - opts: Optional parameters and Req options.

  ## Returns
    - {:ok, response_map} on success (with :content, :model, :usage, :tool_calls keys)
    - {:error, reason} on failure
  """
  def chat_completion(request, opts \\ []) do
    api_format = Keyword.get(opts, :api_format, :openai)

    case BackplaneClient.post(request_path(api_format), request_body(api_format, request), opts) do
      {:ok, %{"status" => status} = body}
      when api_format == :responses and status != "completed" ->
        {:error,
         %BackplaneError{message: "Backplane response did not complete.", body: body["error"]}}

      {:ok, body} when api_format == :responses and not is_map(body) ->
        {:error, %BackplaneError{message: "Invalid Backplane response."}}

      {:ok, body} ->
        {:ok, Map.put(normalize_response(api_format, body, request.model), :raw_body, body)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Streams chat completion with a callback function for each chunk.

  The callback receives `{:content, text}` or `{:thinking, text}` tuples.
  """
  def stream_with_callback(request, callback, opts \\ []) do
    api_format = Keyword.get(opts, :api_format, :openai)
    relay = fn _frame, decoded -> dispatch_decoded_sse(decoded, api_format, callback) end
    with {:ok, _usage} <- stream_events(request, relay, opts), do: {:ok, :streaming_complete}
  end

  @doc "Relays complete SSE frames, returning usage only after the protocol terminator."
  def stream_events(request, callback, opts) do
    format = Keyword.get(opts, :api_format, :openai)
    body = request_body(format, Map.put(request, :stream, true))
    opts = Keyword.put(opts, :into, BackplaneStream.into(format, callback))

    with {:ok, usage} <-
           request_path(format)
           |> BackplaneClient.post(body, opts)
           |> BackplaneStream.finish() do
      {:ok, normalize_usage(usage)}
    end
  end

  @doc """
  Sends an image generation request through Backplane.

  ## Parameters
    - params: Map with prompt, model, n, size, quality, response_format, style

  ## Returns
    - {:ok, response_body} on success
    - {:error, reason} on failure
  """
  def image_generation(params, req_opts \\ []) do
    BackplaneClient.post("/v1/images/generations", params, req_opts)
  end

  @doc "Sends an embeddings request through Backplane."
  def embeddings(params, req_opts \\ []) do
    BackplaneClient.post("/v1/embeddings", params, req_opts)
  end

  @doc "Lists models exposed by Backplane."
  def list_models(req_opts \\ []) do
    BackplaneClient.get("/v1/models", req_opts)
  end

  # -- Private: Request Building --

  defp request_path(:responses), do: "/v1/responses"
  defp request_path(:anthropic), do: "/v1/messages"
  defp request_path(_), do: "/v1/chat/completions"

  defp request_body(:responses, request) do
    request.params
    |> Map.put("model", request.model)
    |> Map.put("input", request.input)
    |> Map.put("store", false)
    |> Map.put("stream", request.stream)
    |> maybe_put("instructions", request[:system])
  end

  defp request_body(:anthropic, request) do
    params = request[:params] || %{}

    %{
      "model" => request.model,
      "messages" => Enum.map(request.messages || [], &wire_message/1),
      "max_tokens" => param(params, :max_tokens) || 4096,
      "stream" => request[:stream] == true
    }
    |> maybe_put("system", request[:system])
    |> maybe_put("temperature", param(params, :temperature))
    |> maybe_put("top_p", param(params, :top_p))
    |> maybe_put("tools", request[:tools])
    |> maybe_put("tool_choice", request[:tool_choice])
  end

  defp request_body(_openai, request) do
    params = request[:params] || %{}

    %{
      "model" => request.model,
      "messages" => openai_messages(request),
      "stream" => request[:stream] == true
    }
    |> maybe_put("temperature", param(params, :temperature))
    |> maybe_put("max_tokens", param(params, :max_tokens))
    |> maybe_put("top_p", param(params, :top_p))
    |> maybe_put("tools", request[:tools])
    |> maybe_put("tool_choice", request[:tool_choice])
    |> maybe_put("stream_options", request[:stream_options])
  end

  defp openai_messages(request) do
    system_messages =
      case request[:system] do
        nil -> []
        "" -> []
        system -> [%{"role" => "system", "content" => system}]
      end

    system_messages ++ Enum.map(request.messages || [], &wire_message/1)
  end

  defp wire_message(%{"role" => _} = message), do: message

  defp wire_message(message) do
    message
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.update!("role", &to_string/1)
  end

  defp param(params, key), do: params[key] || params[to_string(key)]

  # -- Private: Response Normalization --

  defp normalize_response(:anthropic, body, fallback_model) when is_map(body) do
    %{
      content: anthropic_text(body["content"] || body[:content]),
      model: body["model"] || body[:model] || fallback_model,
      usage: normalize_usage(body["usage"] || body[:usage]),
      tool_calls:
        Enum.filter(
          List.wrap(body["content"] || body[:content]),
          &match?(%{"type" => "tool_use"}, &1)
        )
    }
  end

  defp normalize_response(_openai, body, fallback_model) when is_map(body) do
    choice = first_choice(body)
    message = choice["message"] || choice[:message] || %{}

    %{
      content: message["content"] || message[:content] || body["output_text"] || "",
      model: body["model"] || body[:model] || fallback_model,
      usage: normalize_usage(body["usage"] || body[:usage]),
      tool_calls: message["tool_calls"] || message[:tool_calls] || []
    }
  end

  defp normalize_response(_format, body, fallback_model) do
    %{content: to_string(body), model: fallback_model, usage: %{}, tool_calls: []}
  end

  defp first_choice(%{"choices" => [choice | _]}), do: choice
  defp first_choice(%{choices: [choice | _]}), do: choice
  defp first_choice(_body), do: %{}

  defp anthropic_text(content) when is_binary(content), do: content

  defp anthropic_text(content) when is_list(content) do
    Enum.map_join(content, "", fn
      %{"type" => "text", "text" => text} -> text
      %{type: "text", text: text} -> text
      _ -> ""
    end)
  end

  defp anthropic_text(_content), do: ""

  defp normalize_usage(usage) when is_map(usage) and map_size(usage) > 0 do
    prompt = param(usage, :input_tokens) || param(usage, :prompt_tokens)
    completion = param(usage, :output_tokens) || param(usage, :completion_tokens)
    total = param(usage, :total_tokens) || sum_tokens(prompt, completion)
    %{prompt_tokens: prompt, completion_tokens: completion, total_tokens: total}
  end

  defp normalize_usage(_), do: %{}

  defp sum_tokens(a, b) when is_integer(a) and is_integer(b), do: a + b
  defp sum_tokens(_, _), do: nil

  defp dispatch_decoded_sse(decoded, :anthropic, callback) do
    delta = decoded["delta"] || %{}

    cond do
      is_binary(delta["text"]) -> callback.({:content, delta["text"]})
      is_binary(delta["thinking"]) -> callback.({:thinking, delta["thinking"]})
      true -> :ok
    end
  end

  defp dispatch_decoded_sse(decoded, _openai, callback) do
    delta =
      decoded
      |> first_choice()
      |> then(&(&1["delta"] || &1[:delta] || %{}))

    cond do
      is_binary(delta["content"]) -> callback.({:content, delta["content"]})
      is_binary(delta[:content]) -> callback.({:content, delta[:content]})
      is_binary(delta["reasoning_content"]) -> callback.({:thinking, delta["reasoning_content"]})
      is_binary(delta[:reasoning_content]) -> callback.({:thinking, delta[:reasoning_content]})
      true -> :ok
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
