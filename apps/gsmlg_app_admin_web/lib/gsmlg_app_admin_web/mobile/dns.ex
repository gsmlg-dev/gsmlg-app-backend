defmodule GsmlgAppAdminWeb.Mobile.DNS do
  @moduledoc """
  Resolves one public DNS name at the operator's designated recursive resolver.
  Clients have no control over transport, resolver, port or retry policy.
  """

  @types %{
    "A" => :a,
    "AAAA" => :aaaa,
    "CNAME" => :cname,
    "MX" => :mx,
    "NS" => :ns,
    "TXT" => :txt
  }
  @reserved ~w(local localhost localdomain internal lan home arpa onion invalid)
  @timeout 3_000

  @doc "Checks that the configured resolver is a numeric address with a valid port."
  @spec enabled?() :: boolean()
  def enabled?, do: match?({:ok, _}, resolver())

  @doc "Returns up to 32 printable answers. NXDOMAIN and NODATA return empty lists."
  @spec lookup(map()) :: {:ok, map()} | {:error, :disabled | :invalid_input | :lookup_failed}
  def lookup(params) do
    with {:ok, server} <- resolver(),
         {:ok, name, type} <- validate(params),
         {:ok, values} <- resolve(server, name, Map.fetch!(@types, type)) do
      {:ok, %{type: type, data: values}}
    end
  end

  defp resolver do
    config = Application.get_env(:gsmlg_app_admin_web, :mobile_lookup, [])

    with address when is_binary(address) <- config[:resolver],
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(address)),
         {port, ""} when port in 1..65_535 <- Integer.parse(config[:port] || "53") do
      {:ok, {ip, port}}
    else
      _ -> {:error, :disabled}
    end
  end

  defp validate(%{"query" => domain, "type" => type} = params)
       when map_size(params) == 2 and is_binary(domain) and byte_size(domain) in 1..254 and
              is_map_key(@types, type) do
    name = domain |> String.replace_suffix(".", "") |> String.downcase(:ascii)
    labels = String.split(name, ".")
    suffix = List.last(labels)

    if byte_size(name) <= 253 and length(labels) > 1 and suffix not in @reserved and
         Regex.match?(~r/\A[a-z]/, suffix) and Enum.all?(labels, &valid_label?/1) do
      {:ok, String.to_charlist(name <> "."), type}
    else
      {:error, :invalid_input}
    end
  end

  defp validate(_), do: {:error, :invalid_input}

  defp valid_label?(label) do
    byte_size(label) in 1..63 and Regex.match?(~r/\A[a-z0-9_](?:[a-z0-9_-]*[a-z0-9_])?\z/, label)
  end

  defp resolve(server, name, type) do
    opts = [nameservers: [server], alt_nameservers: [], retry: 1, timeout: @timeout]

    case :inet_res.resolve(name, :in, type, opts, @timeout) do
      {:ok, message} -> {:ok, answers(message, type)}
      {:error, :nxdomain} -> {:ok, []}
      {:error, _} -> {:error, :lookup_failed}
    end
  end

  defp answers(message, type) do
    message
    |> :inet_dns.msg(:anlist)
    |> Enum.filter(&(:inet_dns.rr(&1, :class) == :in and :inet_dns.rr(&1, :type) == type))
    |> Enum.take(32)
    |> Enum.map(&display(type, :inet_dns.rr(&1, :data)))
    |> Enum.filter(&(byte_size(&1) in 1..2048 and String.valid?(&1)))
    |> Enum.map(&String.replace(&1, ~r/[[:cntrl:]]/u, " "))
    |> Enum.uniq()
  end

  defp display(type, ip) when type in [:a, :aaaa], do: ip |> :inet.ntoa() |> List.to_string()

  defp display(:mx, {priority, name}),
    do: Integer.to_string(priority) <> " " <> List.to_string(name)

  defp display(:txt, strings), do: IO.iodata_to_binary(strings)
  defp display(_type, name), do: List.to_string(name)
end
