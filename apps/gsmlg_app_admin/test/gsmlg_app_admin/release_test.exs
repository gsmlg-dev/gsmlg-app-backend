defmodule GsmlgAppAdmin.ReleaseTest do
  use GsmlgAppAdmin.DataCase, async: false

  import ExUnit.CaptureIO

  alias GsmlgAppAdmin.Accounts
  alias GsmlgAppAdmin.Apps
  alias GsmlgAppAdmin.Mobile
  alias GsmlgAppAdmin.Release
  alias GsmlgAppAdmin.TestFixtures

  @moduletag :tmp_dir
  @email "owner@example.test"

  setup %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "password")
    password = :crypto.strong_rand_bytes(24) |> Base.url_encode64()
    File.write!(path, password <> "\r\n")
    set_env("BOOTSTRAP_ADMIN_EMAIL", @email)
    set_env("BOOTSTRAP_ADMIN_PASSWORD_FILE", path)
    %{password: password, path: path}
  end

  test "regular seeding creates only catalog data even when bootstrap is configured" do
    capture_io(fn ->
      Release.seed()
      Release.seed()
    end)

    assert Accounts.list_users() == []
    assert {:ok, apps} = Apps.list_active_with_store_links()
    assert Enum.any?(apps, &(&1.label == "geoip_lookup" and &1.store_links != []))
  end

  test "private App enrollment issues no device tokens and cannot replace a password", context do
    set_env("MOBILE_ENROLL_EMAIL", @email)
    set_env("MOBILE_ENROLL_PASSWORD_FILE", context.path)
    assert capture_io(&Release.enroll_mobile/0) == "Mobile account enrolled.\n"
    assert Repo.aggregate(Mobile.Device, :count) == 0
    assert Enum.all?(Accounts.list_users(), &(&1.role == :user and not &1.is_admin))

    File.write!(context.path, "different-password")
    assert_raise RuntimeError, "Mobile account already exists", &Release.enroll_mobile/0
    assert {:ok, _} = Mobile.login(@email, context.password, "Phone")
  end

  test "explicit bootstrap creates one administrator without printing credentials", context do
    output = capture_io(fn -> assert :ok = Release.bootstrap_admin() end)
    refute output =~ context.password
    refute output =~ @email
    assert [admin] = Accounts.list_users()
    assert to_string(admin.email) == @email
    assert admin.is_admin and admin.role == :admin and admin.status == :active
    assert Bcrypt.verify_pass(context.password, admin.hashed_password)

    System.put_env("BOOTSTRAP_ADMIN_EMAIL", "other@example.test")
    File.write!(context.path, :crypto.strong_rand_bytes(24) |> Base.url_encode64())
    assert_raise RuntimeError, "An administrator already exists", &Release.bootstrap_admin/0
    assert [unchanged] = Accounts.list_users()
    assert unchanged.hashed_password == admin.hashed_password
    assert unchanged.id == admin.id
  end

  test "an existing account with the same email cannot be promoted" do
    user = TestFixtures.insert_user(%{email: @email})
    System.put_env("BOOTSTRAP_ADMIN_EMAIL", String.upcase(@email))
    assert_raise RuntimeError, "This email already belongs to a user", &Release.bootstrap_admin/0
    assert [unchanged] = Accounts.list_users()
    refute unchanged.is_admin
    assert unchanged.hashed_password == user.hashed_password
  end

  test "rejects missing and invalid inputs before provisioning", %{path: path} do
    invalid = [
      "",
      "        ",
      "short",
      " leading",
      "two lines\nof input",
      String.duplicate("a", 73)
    ]

    for password <- invalid do
      File.write!(path, password)
      assert_raise RuntimeError, ~r/Expected a single password/, &Release.bootstrap_admin/0
    end

    File.rm!(path)

    assert_raise RuntimeError,
                 ~r/Cannot read BOOTSTRAP_ADMIN_PASSWORD_FILE/,
                 &Release.bootstrap_admin/0

    System.put_env("BOOTSTRAP_ADMIN_EMAIL", "")
    assert_raise RuntimeError, "Invalid BOOTSTRAP_ADMIN_EMAIL", &Release.bootstrap_admin/0
    assert Accounts.list_users() == []
  end

  defp set_env(key, value) do
    original = System.get_env(key)

    on_exit(fn ->
      if original, do: System.put_env(key, original), else: System.delete_env(key)
    end)

    System.put_env(key, value)
  end
end
