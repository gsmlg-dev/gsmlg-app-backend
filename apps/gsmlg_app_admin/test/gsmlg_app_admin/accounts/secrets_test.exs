defmodule GsmlgAppAdmin.Accounts.SecretsTest do
  use GsmlgAppAdmin.DataCase, async: false

  alias AshAuthentication.Jwt
  alias GsmlgAppAdmin.Accounts.Secrets
  alias GsmlgAppAdmin.Accounts.User

  setup do
    original = Application.fetch_env!(:gsmlg_app_admin, :token_signing_secret)
    on_exit(fn -> Application.put_env(:gsmlg_app_admin, :token_signing_secret, original) end)

    :ok
  end

  test "tokens issued before rotation fail under the new runtime key" do
    user = GsmlgAppAdmin.TestFixtures.insert_user()
    Application.put_env(:gsmlg_app_admin, :token_signing_secret, :crypto.strong_rand_bytes(64))
    assert {:ok, old, _} = Jwt.token_for_user(user)
    assert {:ok, _, User} = Jwt.verify(old, User)
    Application.put_env(:gsmlg_app_admin, :token_signing_secret, :crypto.strong_rand_bytes(64))
    assert :error = Jwt.verify(old, User)
    assert {:ok, new, _} = Jwt.token_for_user(user)
    assert {:ok, _, User} = Jwt.verify(new, User)
  end

  test "the token callback uses only the current signing secret, never the endpoint key" do
    for value <- [String.duplicate("a", 64), String.duplicate("b", 64)] do
      Application.put_env(:gsmlg_app_admin, :token_signing_secret, value)

      assert {:ok, ^value} =
               Secrets.secret_for([:authentication, :tokens, :signing_secret], User, [], %{})
    end

    Application.delete_env(:gsmlg_app_admin, :token_signing_secret)
    assert :error = Secrets.secret_for([:authentication, :tokens, :signing_secret], User, [], %{})
  end
end
