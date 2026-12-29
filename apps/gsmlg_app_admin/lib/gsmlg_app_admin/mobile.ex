defmodule GsmlgAppAdmin.Mobile do
  @moduledoc """
  Credentials for the app are independent from console authentication.

  An account owns one gateway key regardless of how many devices sign in. A
  device is one sign-in, not a client-supplied identifier. Only digests of
  the latest pair of opaque tokens are persisted for each sign-in.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Changeset
  alias GsmlgAppAdmin.Accounts.User
  alias GsmlgAppAdmin.AI.ApiKey
  alias GsmlgAppAdmin.Mobile.Account
  alias GsmlgAppAdmin.Mobile.Device
  alias GsmlgAppAdmin.Repo

  @access_seconds 900
  @session_days 30
  @scopes [:chat_completions, :messages, :models_list]
  @device_fields [:id, :name, :created_at, :last_active_at]

  @typep error ::
           {:error, :invalid_input | :email_taken | :not_found | :unauthorized | :unavailable}
  @typep session :: %{
           access_token: String.t(),
           refresh_token: String.t(),
           token_type: String.t(),
           account_id: String.t(),
           device_id: String.t(),
           expires_in: pos_integer()
         }

  @doc "Provisions an app identity, its gateway key and the initial device atomically."
  @spec register(term(), term(), term()) :: {:ok, session()} | error()
  def register(email, password, device_name) do
    with {:ok, name} <- normalize_name(device_name) do
      provision(email, password, &new_device(&1.id, name))
    end
  end

  @doc "Creates a private App account from a release task without issuing device credentials."
  @spec enroll(term(), term()) :: {:ok, :enrolled} | error()
  def enroll(email, password), do: provision(email, password, fn _ -> {:ok, :enrolled} end)

  defp provision(email, password, finish) do
    with {:ok, email} <- credentials(email, password) do
      account = %Account{
        id: Ecto.UUID.generate(),
        email: email,
        hashed_password: Bcrypt.hash_pwd_salt(password)
      }

      # users.hashed_password is NOT NULL. Discard a random, independent
      # credential that cannot be supplied by the whitespace-trimming console.
      owner_hash = Bcrypt.hash_pwd_salt(random_token() <> "\n")

      Repo.transact(fn ->
        with {:ok, owner} <- create_owner(account.id, owner_hash),
             {:ok, key} <- create_key(owner.id),
             {:ok, account} <- insert_account(account, key.id) do
          finish.(account)
        end
      end)
    end
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
  end

  @doc "Authenticates app credentials and creates a distinct device session."
  @spec login(term(), term(), term()) :: {:ok, session()} | error()
  def login(email, password, device_name) do
    with {:ok, email} <- credentials(email, password),
         {:ok, name} <- normalize_name(device_name),
         {:ok, account} <- verify_password(Repo.get_by(Account, email: email), password) do
      Repo.transact(fn ->
        query =
          from active in active_accounts(),
            where:
              active.id == ^account.id and active.hashed_password == ^account.hashed_password,
            select: active.id,
            lock: "FOR UPDATE"

        case Repo.one(query) do
          nil -> {:error, :unauthorized}
          id -> new_device(id, name)
        end
      end)
    end
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
  end

  @doc "Rotates both tokens once, without extending the device's thirty-day lifetime."
  @spec refresh(term()) :: {:ok, session()} | error()
  def refresh(<<"gsr_", _::binary-size(43)>> = token) do
    digest = :crypto.hash(:sha256, token)

    # PostgreSQL rechecks the digest after a concurrent refresh or revoke
    # releases the row lock. A second caller cannot obtain a fresh token pair.
    query =
      from [_, _, _, device] in active_devices(),
        where: device.refresh_digest == ^digest,
        select: device,
        lock: "FOR UPDATE"

    Repo.transact(fn ->
      case Repo.one(query) do
        nil -> {:error, :unauthorized}
        device -> issue(device)
      end
    end)
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
  end

  def refresh(_token), do: {:error, :unauthorized}

  @doc "Loads only the app profile, current device and effective gateway authorization."
  @spec authenticate(term()) ::
          {:ok, %{account: map(), device: map(), api_key: ApiKey.t()}} | error()
  def authenticate(<<"gsa_", _::binary-size(43)>> = token) do
    digest = :crypto.hash(:sha256, token)
    now = DateTime.utc_now()

    query =
      from [account, key, _owner, device] in active_devices(),
        where: device.access_digest == ^digest and device.access_expires_at > ^now,
        select: {map(account, [:id, :email]), key, map(device, ^@device_fields)}

    case Repo.one(query) do
      nil ->
        {:error, :unauthorized}

      {account, key, device} ->
        scopes = Enum.filter(key.scopes || [], &(&1 in permitted_scopes(key.allowed_models)))
        device = mark_active(device, digest, now)
        {:ok, %{account: account, api_key: %{key | scopes: scopes}, device: device}}
    end
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
  end

  def authenticate(_token), do: {:error, :unauthorized}

  @doc "Only an explicitly permitted vision model can be used for mobile OCR."
  def ocr_model(allowed_models) do
    model = Application.get_env(:gsmlg_app_admin, __MODULE__, [])[:ocr_model]
    if is_binary(model) and model != "" and model in (allowed_models || []), do: model
  end

  defp permitted_scopes(allowed_models) do
    if ocr_model(allowed_models), do: [:ocr | @scopes], else: @scopes
  end

  @doc "An optional subset of the authorized catalog verified for Chat Completions."
  def chat_models(models) do
    case Application.get_env(:gsmlg_app_admin, __MODULE__, [])[:chat_models] do
      [_ | _] = chat -> Enum.filter(models, &((&1["id"] || &1[:id]) in chat))
      _ -> models
    end
  end

  @doc "Lists unexpired sessions for one authenticated account, most recently active first."
  @spec list_devices(String.t()) :: {:ok, [map()]} | {:error, :unavailable}
  def list_devices(account_id) do
    query =
      from device in Device,
        where:
          device.account_id == ^account_id and device.refresh_expires_at > ^DateTime.utc_now(),
        select: map(device, ^@device_fields),
        order_by: [desc: device.last_active_at]

    {:ok, Repo.all(query)}
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
  end

  @doc "Changes the display name of a device owned by this account."
  @spec rename_device(String.t(), term(), term()) :: {:ok, map()} | error()
  def rename_device(account_id, device_id, name) do
    with {:ok, name} <- normalize_name(name),
         {:ok, query} <- owned_device(account_id, device_id) do
      returning = from device in query, select: map(device, ^@device_fields)

      case Repo.update_all(returning, set: [name: name]) do
        {1, [device]} -> {:ok, device}
        _ -> {:error, :not_found}
      end
    end
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
  end

  @doc "Logs a device out by removing both of its credentials in one operation."
  @spec revoke_device(String.t(), term()) :: :ok | error()
  def revoke_device(account_id, device_id) do
    with {:ok, query} <- owned_device(account_id, device_id) do
      case Repo.delete_all(query) do
        {1, _} -> :ok
        _ -> {:error, :not_found}
      end
    end
  rescue
    DBConnection.ConnectionError -> {:error, :unavailable}
  end

  defp owned_device(account_id, device_id) do
    case Ecto.UUID.cast(device_id) do
      {:ok, id} ->
        query =
          from device in Device,
            where: device.account_id == ^account_id and device.id == ^id,
            where: device.refresh_expires_at > ^DateTime.utc_now()

        {:ok, query}

      :error ->
        {:error, :not_found}
    end
  end

  defp active_accounts do
    now = DateTime.utc_now()

    from account in Account,
      join: key in ApiKey,
      on: key.id == account.api_key_id,
      join: owner in User,
      on: owner.id == key.user_id,
      where:
        account.is_active and key.is_active and (is_nil(key.expires_at) or key.expires_at > ^now),
      where: owner.status == ^:active and owner.role == ^:user and not owner.is_admin,
      where: is_nil(owner.locked_until) or owner.locked_until <= ^now
  end

  defp active_devices do
    from account in active_accounts(),
      join: device in Device,
      on: device.account_id == account.id,
      where: device.refresh_expires_at > ^DateTime.utc_now()
  end

  defp new_device(account_id, name) do
    expired =
      from device in Device,
        where:
          device.account_id == ^account_id and device.refresh_expires_at <= ^DateTime.utc_now()

    Repo.delete_all(expired)

    issue(%Device{
      account_id: account_id,
      name: name,
      refresh_expires_at: DateTime.add(DateTime.utc_now(), @session_days, :day)
    })
  end

  defp issue(device) do
    access = "gsa_" <> random_token()
    refresh = "gsr_" <> random_token()
    now = DateTime.utc_now()
    ttl = min(@access_seconds, DateTime.diff(device.refresh_expires_at, now))

    if ttl > 0 do
      changes =
        Changeset.change(device,
          access_digest: :crypto.hash(:sha256, access),
          refresh_digest: :crypto.hash(:sha256, refresh),
          access_expires_at: DateTime.add(now, ttl),
          last_active_at: now
        )

      case Repo.insert_or_update(changes) do
        {:ok, saved} ->
          {:ok,
           %{
             account_id: saved.account_id,
             device_id: saved.id,
             access_token: access,
             refresh_token: refresh,
             expires_in: ttl,
             token_type: "Bearer"
           }}

        {:error, _reason} ->
          {:error, :unavailable}
      end
    else
      {:error, :unauthorized}
    end
  end

  defp mark_active(device, digest, now) do
    # Avoid writing on every generation or model lookup.
    if DateTime.diff(now, device.last_active_at) >= 300 do
      query =
        from entry in Device,
          where: entry.access_digest == ^digest and entry.last_active_at == ^device.last_active_at

      Repo.update_all(query, set: [last_active_at: now])
      %{device | last_active_at: now}
    else
      device
    end
  end

  defp create_owner(account_id, hash) do
    attrs = %{
      email: "#{account_id}@mobile.invalid",
      hashed_password: hash,
      role: :user,
      status: :active,
      is_admin: false
    }

    case Ash.create(User, attrs, action: :seed_admin, authorize?: false) do
      {:ok, user} -> {:ok, user}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp create_key(owner_id) do
    config = Application.get_env(:gsmlg_app_admin, __MODULE__, [])

    attrs = %{
      name: "GSMLG App",
      user_id: owner_id,
      scopes: permitted_scopes(config[:allowed_models]),
      allowed_models: Keyword.get(config, :allowed_models, []),
      rate_limit_rpm: Keyword.get(config, :rate_limit_rpm, 30),
      rate_limit_rpd: Keyword.get(config, :rate_limit_rpd, 500)
    }

    case Ash.create(ApiKey, attrs, action: :create, authorize?: false) do
      {:ok, key} -> {:ok, key}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp insert_account(account, key_id) do
    account
    |> Changeset.change(api_key_id: key_id)
    |> Changeset.unique_constraint(:email)
    |> Repo.insert()
    |> case do
      {:ok, account} -> {:ok, account}
      {:error, _reason} -> {:error, :email_taken}
    end
  end

  defp credentials(email, password)
       when is_binary(email) and byte_size(email) <= 254 and
              is_binary(password) and byte_size(password) in 8..72 do
    email = String.downcase(String.trim(email))

    if String.valid?(email) and Regex.match?(~r/\A[^\s@\p{Cc}]+@[^\s@\p{Cc}]+\z/u, email) and
         not String.ends_with?(email, "@mobile.invalid") and String.valid?(password) and
         String.length(password) >= 8 and String.trim(password) != "" and
         not String.contains?(password, "\0") do
      {:ok, email}
    else
      {:error, :invalid_input}
    end
  end

  defp credentials(_email, _password), do: {:error, :invalid_input}

  defp verify_password(nil, _password) do
    Bcrypt.no_user_verify()
    {:error, :unauthorized}
  end

  defp verify_password(account, password) do
    if Bcrypt.verify_pass(password, account.hashed_password),
      do: {:ok, account},
      else: {:error, :unauthorized}
  end

  defp normalize_name(name) when is_binary(name) and byte_size(name) <= 400 do
    name = String.trim(name)

    if String.valid?(name) and length(String.to_charlist(name)) in 1..100 and
         not Regex.match?(~r/\p{Cc}/u, name) do
      {:ok, name}
    else
      {:error, :invalid_input}
    end
  end

  defp normalize_name(_name), do: {:error, :invalid_input}

  defp random_token, do: :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
end
