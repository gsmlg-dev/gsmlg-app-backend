defmodule GsmlgAppAdminWeb.Api.V1.ResponsesRequest do
  @moduledoc """
  Accepts self-contained App prompts and client-executed functions. Backplane
  credentials are shared, so no server-side objects can be stored or referenced.
  """
  alias GsmlgAppAdminWeb.Api.V1.RequestHelpers

  @options ~w(temperature top_p max_output_tokens tools tool_choice parallel_tool_calls reasoning text)
  @allowed ~w(model input stream instructions store background) ++ @options

  @doc "Validates the stateless Responses subset and builds a gateway request."
  @spec parse(map()) :: {:ok, map()} | {:error, String.t()}
  def parse(params) do
    with {:ok, model} <- RequestHelpers.validate_model(params["model"]),
         :ok <- validate(params) do
      {:ok,
       %{
         model: model,
         input: params["input"],
         system: params["instructions"],
         stream: params["stream"] == true,
         params: Map.take(params, @options)
       }}
    end
  end

  defp validate(params) do
    cond do
      not stateless?(params) ->
        {:error, "Only inline, stateless requests with store=false are supported."}

      not valid_input?(params["input"]) ->
        {:error, "input must contain text, inline messages or function calls and outputs."}

      not valid_tools?(params["tools"]) or not valid_choice?(params["tool_choice"]) ->
        {:error, "Only client-executed function tools are supported."}

      not valid_options?(params) ->
        {:error, "Invalid instructions, stream or generation options."}

      true ->
        :ok
    end
  end

  defp stateless?(params) do
    only?(params, @allowed) and params["store"] in [nil, false] and
      params["background"] in [nil, false]
  end

  defp valid_options?(params) do
    is_boolean(Map.get(params, "stream", false)) and
      is_binary(Map.get(params, "instructions", "")) and
      is_boolean(Map.get(params, "parallel_tool_calls", false)) and
      Map.get(params, "max_output_tokens", 1) in 1..100_000 and
      in_range?(Map.get(params, "temperature", 1), 2) and
      in_range?(Map.get(params, "top_p", 1), 1)
  end

  defp in_range?(value, maximum), do: is_number(value) and value >= 0 and value <= maximum

  defp valid_input?(items) when is_list(items) and items != [],
    do: Enum.all?(items, &valid_item?/1)

  defp valid_input?(text), do: is_binary(text) and text != ""

  defp valid_item?(
         %{"type" => "function_call", "call_id" => id, "name" => name, "arguments" => args} = item
       ) do
    is_binary(id) and is_binary(name) and is_binary(args) and
      only?(item, ~w(type call_id name arguments))
  end

  defp valid_item?(
         %{"type" => "function_call_output", "call_id" => id, "output" => output} = item
       ) do
    is_binary(id) and is_binary(output) and only?(item, ~w(type call_id output))
  end

  defp valid_item?(%{"role" => role, "content" => content} = item)
       when role in ~w(user assistant developer system) do
    item["type"] in [nil, "message"] and only?(item, ~w(type role content)) and
      (is_binary(content) or
         (is_list(content) and content != [] and Enum.all?(content, &valid_part?/1)))
  end

  defp valid_item?(_item), do: false

  defp valid_part?(%{"type" => type, "text" => text} = part)
       when type in ~w(input_text output_text),
       do: is_binary(text) and only?(part, ~w(type text))

  defp valid_part?(%{"type" => "input_image", "image_url" => "data:image/" <> _} = part),
    do: only?(part, ~w(type image_url detail))

  defp valid_part?(_part), do: false

  defp valid_tools?(nil), do: true

  defp valid_tools?(tools) when is_list(tools) and length(tools) <= 128 do
    Enum.all?(tools, fn
      %{"type" => "function", "name" => name} = tool when is_binary(name) ->
        only?(tool, ~w(type name description parameters strict))

      _ ->
        false
    end)
  end

  defp valid_tools?(_tools), do: false

  defp valid_choice?(%{"type" => "function", "name" => name} = choice),
    do: is_binary(name) and only?(choice, ~w(type name))

  defp valid_choice?(choice), do: choice in [nil, "auto", "none", "required"]

  defp only?(map, fields), do: Map.keys(map) -- fields == []
end
