defmodule GsmlgAppAdmin.AI.BackplaneStream do
  @moduledoc false

  alias GsmlgAppAdmin.AI.BackplaneError

  defstruct buffer: "", usage: %{}, result: :open

  # The HTTP adapter can split a UTF-8 character or a CRLF pair between chunks.
  # Only parse complete events. Forward the original fields, including tool deltas.
  def into(format, callback) do
    fn
      {:data, data}, {req, %{status: status} = resp} when status in 200..299 ->
        stream = feed(resp.body, data, format, callback)
        action = if stream.result == :open, do: :cont, else: :halt
        {action, {req, %{resp | body: stream}}}

      {:data, data}, {req, resp} ->
        {:cont, {req, %{resp | body: (resp.body || "") <> data}}}
    end
  end

  def feed(%__MODULE__{} = stream, data, format, callback) do
    [buffer | frames] = Regex.split(~r/\r?\n\r?\n/, stream.buffer <> data) |> Enum.reverse()

    Enum.reduce_while(Enum.reverse(frames), %{stream | buffer: buffer}, fn frame, acc ->
      consume(frame, acc, format, callback)
    end)
  end

  def feed(_, data, format, callback), do: feed(%__MODULE__{}, data, format, callback)

  def finish({:ok, %__MODULE__{result: :done, usage: usage}}), do: {:ok, usage}
  def finish({:ok, %__MODULE__{result: {:error, _} = error}}), do: error
  def finish({:ok, _}), do: {:error, :incomplete_stream}

  def finish({:error, %BackplaneError{body: body} = error}) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> {:error, %{error | body: decoded}}
      _ -> {:error, %{error | message: "Backplane request failed."}}
    end
  end

  def finish({:error, _} = error), do: error

  defp consume(frame, stream, format, callback) do
    lines = String.split(frame, ~r/\r?\n/)
    data = for "data:" <> value <- lines, do: String.replace_prefix(value, " ", "")

    event =
      Enum.find_value(lines, fn
        "event:" <> name -> String.trim(name)
        _ -> nil
      end)

    case decode(event, Enum.join(data, "\n"), format) do
      :ignore ->
        {:cont, stream}

      :error ->
        {:halt, %{stream | result: {:error, :invalid_stream}}}

      {:error, body} ->
        error = %BackplaneError{message: "Backplane stream failed.", body: body}
        {:halt, %{stream | result: {:error, error}}}

      {:ok, decoded, result} ->
        callback.(frame <> "\n\n", decoded)
        usage = Map.merge(stream.usage, usage(decoded))
        action = if result == :done, do: :halt, else: :cont
        {action, %{stream | usage: usage, result: result}}
    end
  end

  defp decode("error", data, _format) do
    case Jason.decode(data) do
      {:ok, %{} = body} -> {:error, body}
      _ -> :error
    end
  end

  defp decode(_, "", _), do: :ignore
  defp decode(_, "[DONE]", :openai), do: {:ok, %{}, :done}

  defp decode(_, data, format) do
    case Jason.decode(data) do
      {:ok, %{"error" => error} = body} when not is_nil(error) -> {:error, body}
      {:ok, %{"type" => "error"} = body} -> {:error, body}
      {:ok, %{"type" => event} = body} when format == :responses -> response_event(event, body)
      {:ok, %{"type" => "message_stop"} = body} when format == :anthropic -> {:ok, body, :done}
      {:ok, %{} = body} -> {:ok, body, :open}
      _ -> :error
    end
  end

  defp response_event("response.completed", body), do: {:ok, body, :done}

  defp response_event(event, body)
       when event in ["response.failed", "response.incomplete", "response.cancelled"] do
    case body["response"] do
      %{"error" => %{} = error} -> {:error, %{"error" => error}}
      _ -> :error
    end
  end

  defp response_event(_event, body), do: {:ok, body, :open}

  defp usage(%{"response" => %{"usage" => %{} = usage}}), do: usage
  defp usage(%{"message" => %{"usage" => %{} = usage}}), do: usage
  defp usage(%{"usage" => %{} = usage}), do: usage
  defp usage(_), do: %{}
end
