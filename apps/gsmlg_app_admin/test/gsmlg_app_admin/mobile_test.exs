defmodule GsmlgAppAdmin.MobileTest do
  use GsmlgAppAdmin.DataCase, async: true

  alias GsmlgAppAdmin.Accounts.User
  alias GsmlgAppAdmin.AI.ApiKey
  alias GsmlgAppAdmin.Mobile
  alias GsmlgAppAdmin.Mobile.Account
  alias GsmlgAppAdmin.Mobile.Device

  @password "testing-app-session"

  setup do
    %{email: "mobile-#{Ecto.UUID.generate()}@example.test"}
  end

  test "app credentials are isolated from the console and duplicates roll back", %{email: email} do
    assert {:ok, pair} = Mobile.register(String.upcase(email), @password, " Phone ")
    assert pair.token_type == "Bearer"
    assert pair.expires_in == 900
    assert {:ok, auth} = Mobile.authenticate(pair.access_token)
    assert auth.account == %{id: pair.account_id, email: email}
    assert auth.device.name == "Phone"
    assert auth.device.id == pair.device_id
    assert auth.api_key.scopes == [:chat_completions, :messages, :models_list]
    refute Map.has_key?(auth.api_key, :__raw_key__)
    assert {:ok, owner} = Ash.get(User, auth.api_key.user_id, authorize?: false)
    assert to_string(owner.email) == "#{pair.account_id}@mobile.invalid"
    refute owner.is_admin
    refute Bcrypt.verify_pass(@password, owner.hashed_password)
    assert {:error, :invalid_input} = Mobile.login(to_string(owner.email), @password, "Phone")

    before = {Repo.aggregate(User, :count), Repo.aggregate(ApiKey, :count)}
    assert {:error, :email_taken} = Mobile.register(email, @password, "Duplicate")
    assert before == {Repo.aggregate(User, :count), Repo.aggregate(ApiKey, :count)}
    assert {:error, :unauthorized} = Mobile.login(email, "wrong-password", "Tablet")
  end

  test "refresh rotates both digests once, without extending the absolute lifetime", %{
    email: email
  } do
    {:ok, pair} = Mobile.register(email, @password, "Phone")
    device = Repo.get!(Device, pair.device_id)
    assert device.access_digest == :crypto.hash(:sha256, pair.access_token)
    assert device.refresh_digest == :crypto.hash(:sha256, pair.refresh_token)
    assert {:error, :unauthorized} = Mobile.refresh(pair.access_token)
    assert {:error, :unauthorized} = Mobile.authenticate(pair.refresh_token)

    assert {:ok, rotated} = Mobile.refresh(pair.refresh_token)
    assert rotated.device_id == pair.device_id
    assert rotated.account_id == pair.account_id
    refute rotated.access_token == pair.access_token
    refute rotated.refresh_token == pair.refresh_token
    assert {:error, :unauthorized} = Mobile.authenticate(pair.access_token)
    assert {:error, :unauthorized} = Mobile.refresh(pair.refresh_token)
    assert {:ok, _auth} = Mobile.authenticate(rotated.access_token)
    assert Repo.get!(Device, pair.device_id).refresh_expires_at == device.refresh_expires_at
  end

  test "all devices share a quota but can only be renamed and revoked by their owner", %{
    email: email
  } do
    {:ok, phone} = Mobile.register(email, @password, "Phone")
    {:ok, laptop} = Mobile.login(email, @password, "Laptop")
    {:ok, other} = Mobile.register("other-#{email}", @password, "Other")
    {:ok, auth} = Mobile.authenticate(phone.access_token)
    {:ok, foreign} = Mobile.authenticate(other.access_token)
    refute auth.api_key.id == foreign.api_key.id
    refute auth.api_key.user_id == foreign.api_key.user_id
    assert {:ok, _key} = ApiKey.increment_usage(auth.api_key, 1, 17)
    assert {:ok, same} = Mobile.authenticate(laptop.access_token)
    assert same.api_key.id == auth.api_key.id
    assert same.api_key.total_tokens == 17

    account_id = phone.account_id
    assert {:ok, devices} = Mobile.list_devices(account_id)
    assert Enum.sort(Enum.map(devices, & &1.id)) == Enum.sort([phone.device_id, laptop.device_id])
    assert Enum.all?(devices, &(map_size(&1) == 4))

    assert {:error, :not_found} =
             Mobile.rename_device(other.account_id, phone.device_id, "Foreign")

    assert {:error, :not_found} = Mobile.revoke_device(other.account_id, phone.device_id)
    assert {:error, :not_found} = Mobile.revoke_device(account_id, "not-a-uuid")
    assert {:error, :invalid_input} = Mobile.rename_device(account_id, laptop.device_id, " ")
    assert {:ok, %{name: "Tablet"}} = Mobile.rename_device(account_id, laptop.device_id, "Tablet")

    assert :ok = Mobile.revoke_device(account_id, phone.device_id)
    assert {:error, :unauthorized} = Mobile.authenticate(phone.access_token)
    assert {:error, :unauthorized} = Mobile.refresh(phone.refresh_token)
    assert {:ok, [%{name: "Tablet"}]} = Mobile.list_devices(account_id)
    assert {:ok, _auth} = Mobile.authenticate(laptop.access_token)
  end

  test "scope edits can narrow app access, but cannot grant extra scopes", %{email: email} do
    {:ok, pair} = Mobile.register(email, @password, "Desktop")
    {:ok, auth} = Mobile.authenticate(pair.access_token)

    {:ok, limited} =
      ApiKey.update(auth.api_key, %{scopes: [:images, :models_list], allowed_models: ["app"]})

    assert {:ok, %{api_key: key}} = Mobile.authenticate(pair.access_token)
    assert key.scopes == [:models_list]
    assert key.allowed_models == ["app"]
    {:ok, _expired} = ApiKey.update(limited, %{expires_at: DateTime.add(DateTime.utc_now(), -10)})
    assert {:error, :unauthorized} = Mobile.authenticate(pair.access_token)
    assert {:error, :unauthorized} = Mobile.refresh(pair.refresh_token)
  end

  test "a revoked key blocks every credential, including another login", %{email: email} do
    {:ok, pair} = Mobile.register(email, @password, "Phone")
    {:ok, auth} = Mobile.authenticate(pair.access_token)
    {:ok, _key} = ApiKey.revoke(auth.api_key)
    assert {:error, :unauthorized} = Mobile.authenticate(pair.access_token)
    assert {:error, :unauthorized} = Mobile.refresh(pair.refresh_token)
    assert {:error, :unauthorized} = Mobile.login(email, @password, "New")
  end

  test "suspension and account locks take effect on existing devices", %{email: email} do
    {:ok, pair} = Mobile.register(email, @password, "Phone")
    {:ok, auth} = Mobile.authenticate(pair.access_token)
    owner = from user in User, where: user.id == ^auth.api_key.user_id
    Repo.update_all(owner, set: [locked_until: DateTime.add(DateTime.utc_now(), 3600)])
    assert {:error, :unauthorized} = Mobile.authenticate(pair.access_token)
    Repo.update_all(owner, set: [locked_until: nil, status: :suspended])
    assert {:error, :unauthorized} = Mobile.refresh(pair.refresh_token)
    Repo.update_all(owner, set: [status: :active])
    assert {:ok, _auth} = Mobile.authenticate(pair.access_token)

    account = from account in Account, where: account.id == ^pair.account_id
    Repo.update_all(account, set: [is_active: false])
    assert {:error, :unauthorized} = Mobile.authenticate(pair.access_token)
    assert {:error, :unauthorized} = Mobile.refresh(pair.refresh_token)
  end

  test "access expiration allows refresh but device expiration requires sign-in", %{email: email} do
    {:ok, pair} = Mobile.register(email, @password, "Phone")
    device = from entry in Device, where: entry.id == ^pair.device_id
    expired = DateTime.add(DateTime.utc_now(), -60)
    Repo.update_all(device, set: [access_expires_at: expired])
    assert {:error, :unauthorized} = Mobile.authenticate(pair.access_token)
    assert {:ok, rotated} = Mobile.refresh(pair.refresh_token)
    Repo.update_all(device, set: [refresh_expires_at: expired])
    assert {:error, :unauthorized} = Mobile.authenticate(rotated.access_token)
    assert {:error, :unauthorized} = Mobile.refresh(rotated.refresh_token)
    assert {:ok, []} = Mobile.list_devices(pair.account_id)
  end

  test "rejects invalid credentials, oversized and malformed device names", %{email: email} do
    for password <- [
          nil,
          35,
          "short",
          "          ",
          String.duplicate("a", 73),
          "invalid\0password"
        ] do
      assert {:error, :invalid_input} = Mobile.register(email, password, "Phone")
    end

    for name <- [nil, [], "  ", "Phone\0", String.duplicate("a", 101)] do
      assert {:error, :invalid_input} = Mobile.register(email, @password, name)
    end

    assert {:error, :invalid_input} = Mobile.register("not-an-email", @password, "Phone")
    assert {:error, :unauthorized} = Mobile.authenticate(nil)
    assert {:error, :unauthorized} = Mobile.refresh(%{})
  end
end
