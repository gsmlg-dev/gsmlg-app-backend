defmodule GsmlgAppAdminWeb.Mobile.IpLocation do
  @moduledoc """
  Local, read-only geolocation using an operator-provided City or Country MMDB.
  The application owns one protected ETS entry. Replace the file and restart to
  refresh. No IP address is sent to a network service or stored in a cache.
  """

  require Logger

  @max_bytes 256 * 1024 * 1024

  @doc "Loads one optional trusted database at application startup."
  @spec init(String.t() | nil) :: :ok | :disabled
  def init(path) when path in [nil, ""], do: :disabled

  def init(path) do
    case load(path) do
      {:ok, database} ->
        :ets.new(__MODULE__, [:set, :protected, :named_table, read_concurrency: true])
        :ets.insert(__MODULE__, {:database, database})
        :ok

      :error ->
        Logger.warning("Mobile IP location disabled. Check the configured City or Country MMDB.")
        :disabled
    end
  end

  defp load(path) do
    with :absolute <- Path.type(path),
         {:ok, %{type: :regular, size: size}} when size in 1..@max_bytes <- File.stat(path),
         {:ok, bytes} when byte_size(bytes) == size <- File.read(path),
         {:ok, meta, tree, data} <- MMDB2Decoder.parse_database(bytes),
         true <- meta.binary_format_major_version == 2 and meta.ip_version in [4, 6],
         true <- meta.record_size in [24, 28, 32] and meta.node_count > 0 and data != "",
         true <- String.contains?(String.downcase(meta.database_type), ["city", "country"]) do
      {:ok, {meta, tree, data}}
    else
      _ -> :error
    end
  rescue
    # Malformed metadata and truncated sections can raise during decoding.
    _ -> :error
  end

  @doc "True only after the local database has been loaded."
  @spec enabled?() :: boolean()
  def enabled?, do: :ets.whereis(__MODULE__) != :undefined

  @doc "Returns public location fields only, with nil for an unknown IP address."
  @spec lookup(map()) :: {:ok, map()} | {:error, :disabled | :invalid_input | :lookup_failed}
  def lookup(params) do
    with true <- enabled?() || {:error, :disabled},
         {:ok, address} <- parse(params),
         {:ok, result} <- search(address) do
      {:ok, %{data: result}}
    end
  end

  defp parse(%{"query" => address} = params)
       when map_size(params) == 1 and is_binary(address) and byte_size(address) in 2..45 do
    with true <- Regex.match?(~r/\A[0-9a-fA-F:.]+\z/, address),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, ip}
    else
      _ -> {:error, :invalid_input}
    end
  end

  defp parse(_), do: {:error, :invalid_input}

  defp search(address) do
    {meta, tree, data} = :ets.lookup_element(__MODULE__, :database, 2)

    case MMDB2Decoder.lookup(address, meta, tree, data) do
      {:ok, record} when is_map(record) -> {:ok, public_location(record)}
      {:ok, nil} -> {:ok, nil}
      {:error, :ipv6_lookup_in_ipv4_database} -> {:ok, nil}
      _ -> {:error, :lookup_failed}
    end
  rescue
    _ -> {:error, :lookup_failed}
  end

  # Keep the nested MMDB shape expected by the App's IpLocation.fromMmdbRecord.
  defp public_location(record) do
    %{
      continent: place(record["continent"], "code"),
      country: place(record["country"], "iso_code"),
      city: place(record["city"], "geoname_id"),
      subdivisions: Enum.map(Enum.take(record["subdivisions"] || [], 1), &place(&1, "iso_code")),
      location: fields(record["location"], ~w(latitude longitude time_zone)),
      postal: fields(record["postal"], ["code"])
    }
  end

  defp place(nil, _code), do: nil

  defp place(item, code),
    do: Map.put(fields(item, [code]), "names", fields(item["names"], ["en"]))

  defp fields(nil, _keys), do: %{}

  defp fields(item, keys) do
    for key <- keys, value = item[key], valid?(key, value), into: %{}, do: {key, value}
  end

  defp valid?("geoname_id", value), do: is_integer(value) and value > 0
  defp valid?("latitude", value), do: is_number(value) and abs(value) <= 90
  defp valid?("longitude", value), do: is_number(value) and abs(value) <= 180
  defp valid?(_, value), do: is_binary(value) and byte_size(value) <= 256 and String.valid?(value)
end
