defmodule GsmlgAppWeb.AppsCache do
  @moduledoc """
  Manages the apps cache for the public website.

  This module provides functionality to:
  - Sync apps data from the admin API and cache to a static file
  - Load cached apps data for rendering
  - Handle missing or corrupted cache files gracefully

  The cache file is stored in Erlang binary term format for fast loading.
  """

  require Logger

  @cache_filename "apps_cache.bin"

  @doc """
  Returns the path to the cache file.
  """
  @spec cache_path() :: String.t()
  def cache_path do
    Path.join(:code.priv_dir(:gsmlg_app_web), @cache_filename)
  end

  @doc """
  Loads the cached apps data.

  Returns a list of app maps. If the cache file doesn't exist or is corrupted,
  returns an empty list and logs a warning.

  ## Examples

      iex> GsmlgAppWeb.AppsCache.load()
      [%{name: "GeoIP Lookup", label: "geoip_lookup", ...}, ...]
  """
  @spec load(String.t()) :: [map()]
  def load(path \\ cache_path()) do
    case File.read(path) do
      {:ok, binary} ->
        decode_cache(binary)

      {:error, :enoent} ->
        Logger.info("Apps cache file not found, returning empty list")
        []

      {:error, reason} ->
        Logger.warning("Failed to read apps cache: #{inspect(reason)}")
        []
    end
  end

  defp decode_cache(binary) do
    apps = :erlang.binary_to_term(binary, [:safe])

    if valid_apps?(apps) do
      apps
    else
      Logger.warning("Apps cache has invalid records, returning empty list")
      []
    end
  rescue
    ArgumentError ->
      Logger.warning("Apps cache file is corrupted, returning empty list")
      []
  end

  @doc """
  Validates the complete admin response before atomically replacing the cache.

  Takes the admin API base URL as an argument. Uses the ADMIN_API_URL
  environment variable if not provided.

  ## Options

  - `:timeout` - HTTP request timeout in milliseconds (default: 30000)
  - `:cache_path` - destination snapshot (defaults to the app's priv directory)
  - `:req_options` - extra Req options

  ## Examples

      iex> GsmlgAppWeb.AppsCache.sync_from_api("http://localhost:4153")
      {:ok, 5}

      iex> GsmlgAppWeb.AppsCache.sync_from_api()
      {:ok, 5}
  """
  @spec sync_from_api(String.t() | nil, keyword()) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def sync_from_api(admin_api_url \\ nil, opts \\ []) do
    url = admin_api_url || System.get_env("ADMIN_API_URL")

    cond do
      url in [nil, ""] -> {:error, "ADMIN_API_URL not configured"}
      http_url?(url) -> do_sync(url, opts)
      true -> {:error, "Invalid ADMIN_API_URL"}
    end
  end

  defp do_sync(admin_api_url, opts) do
    api_url = String.trim_trailing(admin_api_url, "/") <> "/api/apps"
    timeout = Keyword.get(opts, :timeout, 30_000)
    req_options = Keyword.put(Keyword.get(opts, :req_options, []), :receive_timeout, timeout)

    case Req.get(api_url, req_options) do
      {:ok, %Req.Response{status: 200, body: %{"data" => apps}}} when is_list(apps) ->
        apps = Enum.map(apps, &normalize_app/1)
        write_cache(apps, Keyword.get_lazy(opts, :cache_path, &cache_path/0))

      {:ok, %Req.Response{status: 200}} ->
        {:error, "Invalid apps API response"}

      {:ok, %Req.Response{status: status}} ->
        {:error, "API returned status #{status}"}

      {:error, %Req.TransportError{reason: reason}} ->
        {:error, "Connection failed: #{inspect(reason)}"}

      {:error, reason} ->
        {:error, "Request failed: #{inspect(reason)}"}
    end
  end

  defp normalize_app(%{"store_links" => links} = app) when is_list(links) do
    %{
      name: app["name"],
      label: app["label"],
      short_description: app["short_description"],
      long_description: app["long_description"],
      icon_path: app["icon_path"],
      platforms: app["platforms"],
      category: app["category"],
      display_order: app["display_order"],
      store_links: Enum.map(links, &normalize_store_link/1)
    }
  end

  defp normalize_app(_), do: nil

  defp normalize_store_link(%{"store_type" => type, "url" => url}),
    do: %{store_type: type, url: url}

  defp normalize_store_link(_), do: nil

  defp valid_apps?(apps) do
    is_list(apps) and Enum.all?(apps, &valid_app?/1) and Enum.uniq_by(apps, & &1.label) == apps
  end

  defp valid_app?(
         %{
           long_description: description,
           display_order: order,
           platforms: platforms,
           store_links: links
         } = app
       ) do
    Enum.all?(
      [:label, :name, :short_description, :icon_path, :category],
      &nonempty?(Map.get(app, &1))
    ) and
      (is_nil(description) or is_binary(description)) and is_integer(order) and
      is_list(platforms) and Enum.all?(platforms, &nonempty?/1) and
      is_list(links) and Enum.all?(links, &valid_link?/1)
  end

  defp valid_app?(_), do: false

  defp nonempty?(value), do: is_binary(value) and String.trim(value) != ""

  defp valid_link?(%{store_type: type, url: url}), do: nonempty?(type) and http_url?(url)
  defp valid_link?(_), do: false

  defp http_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}} -> scheme in ["https", "http"] and nonempty?(host)
      _ -> false
    end
  end

  defp http_url?(_), do: false

  defp write_cache(apps, path) do
    if valid_apps?(apps) do
      replace_cache(apps, path)
    else
      {:error, "Invalid apps API records"}
    end
  end

  defp replace_cache(apps, path) do
    # Same directory keeps the rename atomic even if the cache is on a separate mount.
    tmp =
      path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false) <> ".tmp"

    with :ok <- File.write(tmp, :erlang.term_to_binary(apps), [:exclusive, :sync]),
         :ok <- File.rename(tmp, path) do
      Logger.info("Apps cache updated: #{length(apps)} apps written to #{path}")
      {:ok, length(apps)}
    else
      {:error, :eexist} ->
        {:error, "Temporary cache file already exists"}

      {:error, reason} ->
        File.rm(tmp)
        Logger.error("Failed to write apps cache: #{inspect(reason)}")
        {:error, "Failed to write cache: #{inspect(reason)}"}
    end
  end

  @doc """
  Returns the count of cached apps.

  Returns 0 if the cache doesn't exist or is corrupted.
  """
  def count do
    load() |> length()
  end

  @doc """
  Checks if the cache file exists.
  """
  def exists? do
    File.exists?(cache_path())
  end

  @doc """
  Returns the last modified time of the cache file.

  Returns nil if the file doesn't exist.
  """
  def last_modified do
    case File.stat(cache_path()) do
      {:ok, %File.Stat{mtime: mtime}} ->
        mtime
        |> :calendar.datetime_to_gregorian_seconds()
        |> Kernel.-(62_167_219_200)
        |> DateTime.from_unix!()

      {:error, _} ->
        nil
    end
  end
end
