import Config

required = fn name ->
  value = System.get_env(name)

  if is_nil(value) or String.trim(value) == "",
    do: raise("environment variable #{name} is missing or blank")

  value
end

# Release applications are loaded before runtime configuration is evaluated.
if Application.spec(:gsmlg_app_admin, :vsn) != nil do
  models = fn name ->
    System.get_env(name, "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  config :gsmlg_app_admin, GsmlgAppAdmin.Mobile,
    registration_enabled: System.get_env("MOBILE_REGISTRATION_ENABLED") == "true",
    allowed_models: models.("MOBILE_ALLOWED_MODELS"),
    chat_models: models.("MOBILE_CHAT_MODELS"),
    ocr_model: System.get_env("MOBILE_OCR_MODEL", "") |> String.trim(),
    rate_limit_rpm: String.to_integer(System.get_env("MOBILE_RPM", "30")),
    rate_limit_rpd: String.to_integer(System.get_env("MOBILE_RPD", "500"))

  config :gsmlg_app_admin, :backplane,
    server_url: System.get_env("BACKPLANE_SERVER_URL", "http://localhost:4220"),
    auth_token: System.get_env("BACKPLANE_AUTH_TOKEN") || System.get_env("BACKPLANE_API_KEY")
end

if Application.spec(:gsmlg_app_admin_web, :vsn) != nil do
  config :gsmlg_app_admin_web, :mobile_lookup,
    resolver: System.get_env("MOBILE_DNS_RESOLVER"),
    port: System.get_env("MOBILE_DNS_PORT", "53"),
    mmdb_path: System.get_env("MOBILE_IP_MMDB_PATH")
end

if config_env() == :prod and Application.spec(:gsmlg_app_web, :vsn) != nil do
  secret_key_base = required.("SECRET_KEY_BASE")

  config :gsmlg_app_web, GsmlgAppWeb.Endpoint,
    server: true,
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      ip: {0, 0, 0, 0, 0, 0, 0, 0},
      port: String.to_integer(System.get_env("PORT") || "4152")
    ],
    secret_key_base: secret_key_base
end

if config_env() == :prod and Application.spec(:gsmlg_app_admin, :vsn) != nil do
  database_url = required.("DATABASE_URL")

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :gsmlg_app_admin, GsmlgAppAdmin.Repo,
    # ssl: true,
    url: database_url,
    socket_dir: System.get_env("PGHOST"),
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    socket_options: maybe_ipv6

  # Configure Ash Authentication JWT signing secret for production
  jwt_signing_secret = required.("TOKEN_SIGNING_SECRET")

  config :gsmlg_app_admin, token_signing_secret: jwt_signing_secret
  config :ash_authentication, token_signing_secret: jwt_signing_secret

  config :ash_authentication, :jwt, signing_secret: jwt_signing_secret
end

if config_env() == :prod and Application.spec(:gsmlg_app_admin_web, :vsn) != nil do
  admin_ip =
    case System.get_env("ADMIN_BIND_IP") do
      nil ->
        {0, 0, 0, 0, 0, 0, 0, 0}

      address ->
        case :inet.parse_strict_address(String.to_charlist(address)) do
          {:ok, ip} -> ip
          _ -> raise "ADMIN_BIND_IP must be an IPv4 or IPv6 address"
        end
    end

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base = required.("ADMIN_SECRET_KEY_BASE")

  config :gsmlg_app_admin_web, GsmlgAppAdminWeb.Endpoint,
    server: true,
    http: [
      ip: admin_ip,
      port: String.to_integer(System.get_env("ADMIN_PORT") || "4153")
    ],
    secret_key_base: secret_key_base
end
