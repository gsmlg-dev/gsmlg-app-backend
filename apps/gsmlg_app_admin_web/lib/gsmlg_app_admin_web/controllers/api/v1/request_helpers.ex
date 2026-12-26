defmodule GsmlgAppAdminWeb.Api.V1.RequestHelpers do
  @moduledoc """
  Shared helpers for API v1 controllers.
  """

  import Bitwise

  alias GsmlgAppAdmin.AI.BackplaneError

  @doc "Retains native message blocks and tool IDs while applying local request limits."
  def chat_request(params, format) do
    messages = params["messages"]

    %{
      model: params["model"],
      messages: normalize_messages(messages, format),
      stream: params["stream"] == true,
      tools: validate_tools(params["tools"]),
      tool_choice: params["tool_choice"],
      stream_options: if(params["stream"] == true, do: params["stream_options"]),
      system: if(format == :anthropic, do: params["system"]),
      params: %{
        temperature: clamp_float(params["temperature"], 0.0, 2.0),
        max_tokens: clamp_int(params["max_tokens"], 1, 100_000),
        top_p: clamp_float(params["top_p"], 0.0, 1.0)
      }
    }
  end

  defp normalize_messages(messages, format) when is_list(messages) do
    if Enum.all?(messages, &is_map/1) do
      Enum.map(messages, fn
        %{"role" => role} = message when format == :openai and role in ["system", "developer"] ->
          message

        message ->
          Map.put(message, "role", to_string(safe_role(message["role"])))
      end)
    else
      []
    end
  end

  defp normalize_messages(_, _), do: []

  @doc """
  Converts a role string to an existing atom.

  Accepts "user", "assistant", "tool", and "function".
  Any other value (including nil, empty string, or potential atom injection attacks)
  defaults to :user.

  ## Examples

      iex> safe_role("user")
      :user

      iex> safe_role("assistant")
      :assistant

      iex> safe_role("__struct__")
      :user

      iex> safe_role(nil)
      :user

      iex> safe_role("")
      :user
  """
  def safe_role(role) when role in ~w(user assistant tool function),
    do: String.to_existing_atom(role)

  def safe_role(_), do: :user

  @doc """
  Extracts the client IP address from a connection, handling both IPv4 and IPv6.
  """
  def client_ip(%Plug.Conn{remote_ip: ip}) do
    :inet.ntoa(ip) |> to_string()
  end

  @doc """
  Detects whether a request targets an Anthropic-format endpoint based on the path.
  Returns `:anthropic` for `/api/v1/messages`, `:openai` otherwise.
  """
  def api_format(%Plug.Conn{request_path: path}) do
    if String.contains?(path, "/messages") do
      :anthropic
    else
      :openai
    end
  end

  @doc """
  Builds a format-aware JSON error body.

  Anthropic format wraps errors in `%{type: "error", error: %{type: ..., message: ...}}`.
  OpenAI format uses `%{error: %{message: ..., type: ...}}`.
  """
  def error_body(:anthropic, type, message) do
    %{type: "error", error: %{type: type, message: message}}
  end

  def error_body(:openai, type, message) do
    %{error: %{message: message, type: type}}
  end

  @doc """
  Converts a Backplane proxy error into this endpoint's response format.
  """
  def backplane_error_status(%BackplaneError{status: status}) when is_integer(status),
    do: status

  def backplane_error_status(%BackplaneError{}), do: 502

  def backplane_error_body(:anthropic, %BackplaneError{body: %{"type" => "error"} = body}),
    do: body

  def backplane_error_body(:openai, %BackplaneError{body: %{"error" => _error} = body}),
    do: body

  def backplane_error_body(format, %BackplaneError{type: type, message: message}) do
    error_body(format, type || "api_error", message)
  end

  @doc """
  Generates a URL-safe random ID for API response objects.
  """
  def generate_id do
    :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
  end

  @doc """
  Clamps a float parameter to a range, returning nil for invalid values.
  """
  def clamp_float(nil, _min, _max), do: nil
  def clamp_float(val, min, max) when is_number(val), do: val |> max(min) |> min(max)
  def clamp_float(_val, _min, _max), do: nil

  @doc """
  Clamps an integer parameter to a range, returning nil for invalid values.
  """
  def clamp_int(nil, _min, _max), do: nil
  def clamp_int(val, min, max) when is_integer(val), do: val |> max(min) |> min(max)
  def clamp_int(val, min, max) when is_float(val), do: clamp_int(trunc(val), min, max)
  def clamp_int(_val, _min, _max), do: nil

  @max_model_length 256

  @doc """
  Validates a model string for length and format.

  Returns `{:ok, model}` if valid, `{:error, message}` if not.
  """
  def validate_model(nil), do: {:error, "model is required."}
  def validate_model(""), do: {:error, "model is required."}

  def validate_model(model) when is_binary(model) do
    if byte_size(model) > @max_model_length do
      {:error, "model must be #{@max_model_length} characters or fewer."}
    else
      {:ok, model}
    end
  end

  def validate_model(_), do: {:error, "model must be a string."}

  @max_tools 128

  @doc """
  Validates and caps a tools list to prevent oversized payloads.

  Returns the tools list truncated to `@max_tools` items, or nil if not a list.
  """
  def validate_tools(tools) when is_list(tools) and tools != [] do
    Enum.take(tools, @max_tools)
  end

  def validate_tools(_), do: nil

  @doc """
  Validates an image URL for OCR, blocking private/internal addresses.

  Returns `:ok` or `{:error, message}`.
  """
  def validate_image_url(nil), do: :ok
  def validate_image_url(""), do: :ok

  def validate_image_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme} when scheme not in ["http", "https"] ->
        {:error, "Image URL must use http or https scheme."}

      %URI{host: host} when is_binary(host) and host != "" ->
        if private_host?(host) do
          {:error, "Image URL must not point to private or internal addresses."}
        else
          :ok
        end

      _ ->
        {:error, "Invalid image URL."}
    end
  end

  def validate_image_url(_), do: {:error, "Image URL must be a string."}

  @doc """
  Validates and caps the `n` parameter for image generation.
  """
  def validate_image_count(nil), do: nil
  def validate_image_count(n) when is_integer(n), do: min(max(n, 1), 4)
  def validate_image_count(_), do: nil

  @doc """
  Validates a string value against an allowed list, returning a default if invalid.

  Prevents atom exhaustion by keeping user input as strings.
  """
  def safe_enum(val, allowed, default) when is_binary(val) do
    if val in allowed, do: val, else: default
  end

  def safe_enum(_val, _allowed, default), do: default

  # Checks if a hostname resolves to a private/internal IP range (IPv4 and IPv6).
  defp private_host?(host) do
    charlist_host = to_charlist(host)

    ipv4_private? =
      case :inet.getaddr(charlist_host, :inet) do
        {:ok, ip} -> private_ip?(ip)
        {:error, _} -> false
      end

    ipv6_private? =
      case :inet.getaddr(charlist_host, :inet6) do
        {:ok, ip} -> private_ipv6?(ip)
        {:error, _} -> false
      end

    # Block if either resolution yields a private address.
    # Also block if the host cannot be resolved at all (prevents DNS rebinding TOCTOU).
    case {:inet.getaddr(charlist_host, :inet), :inet.getaddr(charlist_host, :inet6)} do
      {{:error, _}, {:error, _}} -> true
      _ -> ipv4_private? or ipv6_private?
    end
  end

  # IPv4 private ranges
  defp private_ip?({127, _, _, _}), do: true
  defp private_ip?({10, _, _, _}), do: true
  defp private_ip?({172, b, _, _}) when b >= 16 and b <= 31, do: true
  defp private_ip?({192, 168, _, _}), do: true
  defp private_ip?({169, 254, _, _}), do: true
  defp private_ip?({0, 0, 0, 0}), do: true
  defp private_ip?(_), do: false

  # IPv6 private/reserved ranges
  # ::1 (loopback)
  defp private_ipv6?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  # :: (unspecified)
  defp private_ipv6?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  # fe80::/10 (link-local)
  defp private_ipv6?({w, _, _, _, _, _, _, _}) when w >= 0xFE80 and w <= 0xFEBF, do: true
  # fc00::/7 (unique local)
  defp private_ipv6?({w, _, _, _, _, _, _, _}) when w >= 0xFC00 and w <= 0xFDFF, do: true
  # ::ffff:0:0/96 (IPv4-mapped) — check the embedded IPv4 address
  defp private_ipv6?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}) do
    a = hi >>> 8
    b = hi &&& 0xFF
    c = lo >>> 8
    d = lo &&& 0xFF
    private_ip?({a, b, c, d})
  end

  defp private_ipv6?(_), do: false
end
