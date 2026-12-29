defmodule GsmlgAppAdminWeb.Api.V1.MobileController do
  @moduledoc """
  Account and service discovery for the native App. An installation is
  registered at sign-in. POST /devices updates only that installation.
  """
  use GsmlgAppAdminWeb, :controller

  alias GsmlgAppAdmin.Mobile
  alias GsmlgAppAdminWeb.Mobile.DNS
  alias GsmlgAppAdminWeb.Mobile.IpLocation

  plug GsmlgAppAdminWeb.Plugs.MobileThrottle when action in [:register, :login, :refresh]

  def preflight(conn, _params), do: send_resp(conn, 204, "")

  def config(conn, _params) do
    json(conn, %{api_version: 1, registration_enabled: registration_enabled?()})
  end

  def register(conn, _params) do
    if registration_enabled?() do
      sign_in(conn, &Mobile.register/3)
    else
      error(conn, :disabled)
    end
  end

  def login(conn, _params), do: sign_in(conn, &Mobile.login/3)

  # Only accept secrets from the body. Query strings can appear in access logs.
  defp sign_in(conn, action) do
    case conn.body_params do
      %{"email" => email, "password" => password, "device_name" => name} ->
        respond(conn, action.(email, password, name))

      _ ->
        error(conn, :invalid_input)
    end
  end

  def refresh(conn, _params) do
    respond(conn, Mobile.refresh(conn.body_params["refresh_token"]))
  end

  def logout(conn, _params) do
    %{account: account, device: device} = conn.assigns.mobile
    respond(conn, Mobile.revoke_device(account.id, device.id))
  end

  def me(conn, _params) do
    %{account: account, device: device} = conn.assigns.mobile
    json(conn, %{id: account.id, email: account.email, device_id: device.id})
  end

  def capabilities(conn, _params) do
    key = conn.assigns.api_key
    scopes = key.scopes || []

    services =
      [
        {:models_list, "models"},
        {:chat_completions, "chat_completions"},
        {:chat_completions, "responses"},
        {:messages, "messages"},
        {:ocr, "ocr"}
      ]
      |> Enum.filter(fn {scope, _} -> scope in scopes end)
      |> Enum.map(&elem(&1, 1))

    lookups =
      for {service, provider} <- [{"dns", DNS}, {"ip_location", IpLocation}],
          provider.enabled?(),
          do: service

    json(conn, %{
      api_version: 1,
      services: ["usage", "whois", "devices" | lookups ++ services],
      responses_storage: false
    })
  end

  def usage(conn, _params) do
    key = conn.assigns.api_key

    json(conn, Map.take(key, [:total_requests, :total_tokens, :rate_limit_rpm, :rate_limit_rpd]))
  end

  def devices(conn, _params) do
    case Mobile.list_devices(conn.assigns.mobile.account.id) do
      {:ok, devices} -> json(conn, %{data: Enum.map(devices, &public_device/1)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def register_device(conn, _params) do
    %{account: account, device: device} = conn.assigns.mobile

    case Mobile.rename_device(account.id, device.id, conn.body_params["device_name"]) do
      {:ok, device} -> json(conn, public_device(device))
      {:error, reason} -> error(conn, reason)
    end
  end

  def revoke_device(conn, %{"id" => id}) do
    respond(conn, Mobile.revoke_device(conn.assigns.mobile.account.id, id))
  end

  def whois(conn, %{"query" => query}) when is_binary(query) and byte_size(query) in 1..253 do
    if Regex.match?(~r/\A[a-zA-Z0-9.:][a-zA-Z0-9.:-]*\z/, query) do
      lookup = Application.get_env(:gsmlg_app_admin_web, :mobile_whois, GSMLG.Whois)

      case lookup.lookup_raw(query) do
        {:ok, entries} when is_list(entries) ->
          data = for {server, data} <- entries, is_binary(data), do: %{server: server, data: data}
          json(conn, %{data: data})

        {:error, reason} when reason in [:nxdomain, :unsupported] ->
          error(conn, :invalid_input)

        _ ->
          error(conn, :lookup_failed)
      end
    else
      error(conn, :invalid_input)
    end
  end

  def whois(conn, _params), do: error(conn, :invalid_input)

  def dns(conn, _params), do: lookup(conn, DNS)
  def ip_location(conn, _params), do: lookup(conn, IpLocation)

  defp lookup(%{query_string: ""} = conn, provider) do
    case provider.lookup(conn.body_params) do
      {:error, :disabled} -> error(conn, :lookup_disabled)
      result -> respond(conn, result)
    end
  end

  defp lookup(conn, _provider), do: error(conn, :invalid_input)

  defp registration_enabled? do
    Application.get_env(:gsmlg_app_admin, Mobile, [])[:registration_enabled] == true
  end

  defp public_device(device), do: Map.take(device, [:id, :name, :created_at, :last_active_at])

  defp respond(conn, {:ok, result}), do: json(conn, result)
  defp respond(conn, :ok), do: send_resp(conn, 204, "")
  defp respond(conn, {:error, reason}), do: error(conn, reason)

  defp error(conn, reason) do
    {status, message} =
      case reason do
        :unauthorized -> {401, "Invalid credentials or expired session."}
        :not_found -> {404, "Device not found."}
        :invalid_input -> {422, "Invalid request."}
        :disabled -> {403, "Registration disabled."}
        :email_taken -> {409, "Account unavailable."}
        :lookup_disabled -> {403, "Lookup service disabled."}
        :lookup_failed -> {502, "Lookup failed."}
        _ -> {503, "Service unavailable."}
      end

    conn |> put_status(status) |> json(%{error: %{type: reason, message: message}})
  end
end
