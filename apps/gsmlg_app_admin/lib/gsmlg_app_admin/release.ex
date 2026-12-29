defmodule GsmlgAppAdmin.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix installed.

  ## Usage

  Run migrations:
      bin/gsmlg_app_backend eval "GsmlgAppAdmin.Release.migrate"

  Create database:
      bin/gsmlg_app_backend eval "GsmlgAppAdmin.Release.create"

  Run seeds:
      bin/gsmlg_app_backend eval "GsmlgAppAdmin.Release.seed"

  Setup (create + migrate + seed):
      bin/gsmlg_app_backend eval "GsmlgAppAdmin.Release.setup"

  Provision the first administrator after migrations:
      bin/gsmlg_app_backend eval "GsmlgAppAdmin.Release.bootstrap_admin()"

  Rollback:
      bin/gsmlg_app_backend eval "GsmlgAppAdmin.Release.rollback(GsmlgAppAdmin.Repo, 20240101000000)"
  """

  alias GsmlgAppAdmin.Accounts.User
  alias GsmlgAppAdmin.Mobile
  alias GsmlgAppAdmin.Repo

  require Ash.Query

  @app :gsmlg_app_admin

  @doc """
  Runs all pending migrations.
  """
  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  @doc """
  Rolls back to a specific migration version.
  """
  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Creates the database if it doesn't exist.
  """
  def create do
    load_app()

    for repo <- repos() do
      case repo.__adapter__().storage_up(repo.config()) do
        :ok ->
          IO.puts("Database #{inspect(repo)} created successfully.")

        {:error, :already_up} ->
          IO.puts("Database #{inspect(repo)} already exists.")

        {:error, _reason} ->
          raise "Failed to create database for #{inspect(repo)}"
      end
    end
  end

  @doc """
  Runs the seed file to populate initial data.
  """
  def seed do
    {:ok, _} = Application.ensure_all_started(@app)

    for repo <- repos() do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn _repo ->
          seed_path = seed_path(repo)

          if File.exists?(seed_path) do
            IO.puts("Running seeds for #{inspect(repo)}...")
            Code.eval_file(seed_path)
            IO.puts("Seeds completed.")
          else
            IO.puts("No seed file found at #{seed_path}")
          end
        end)
    end
  end

  @doc """
  Full database setup: create, migrate, and seed.
  """
  def setup do
    create()
    migrate()
    seed()
  end

  @doc """
  Creates the first administrator explicitly, without modifying any existing user.

  Set BOOTSTRAP_ADMIN_EMAIL and BOOTSTRAP_ADMIN_PASSWORD_FILE only for this
  invocation. The file must contain a single password of at least 8 characters
  and at most 72 bytes, without surrounding whitespace. LF and CRLF file
  terminators are accepted.
  """
  @spec bootstrap_admin() :: :ok
  def bootstrap_admin do
    email = System.fetch_env!("BOOTSTRAP_ADMIN_EMAIL") |> String.trim()

    unless Regex.match?(~r/^[^\s@]+@[^\s@]+$/, email) do
      raise "Invalid BOOTSTRAP_ADMIN_EMAIL"
    end

    password = read_password!("BOOTSTRAP_ADMIN_PASSWORD_FILE")
    {:ok, _} = Application.ensure_all_started(@app)
    hashed_password = Bcrypt.hash_pwd_salt(password)

    case Repo.transact(fn -> create_first_admin(email, hashed_password) end) do
      {:ok, _user} -> IO.puts("Initial administrator created.")
      {:error, :admin_exists} -> raise "An administrator already exists"
      {:error, :email_in_use} -> raise "This email already belongs to a user"
      {:error, _reason} -> raise "Could not create the initial administrator"
    end
  end

  @doc "Enroll one App account without enabling anonymous registration or starting a session."
  @spec enroll_mobile() :: :ok
  def enroll_mobile do
    email = System.fetch_env!("MOBILE_ENROLL_EMAIL")
    password = read_password!("MOBILE_ENROLL_PASSWORD_FILE")
    {:ok, _} = Application.ensure_all_started(@app)

    case Mobile.enroll(email, password) do
      {:ok, :enrolled} -> IO.puts("Mobile account enrolled.")
      {:error, :email_taken} -> raise "Mobile account already exists"
      {:error, :invalid_input} -> raise "Invalid mobile account details"
      {:error, _} -> raise "Unable to enroll mobile account"
    end
  end

  defp read_password!(variable) do
    path = System.fetch_env!(variable)

    case File.read(path) do
      {:ok, contents} ->
        password = String.replace(contents, ~r/\r?\n\z/, "")

        # The sign-in action trims strings. Do not provision an unusable hash.
        unless byte_size(password) <= 72 and String.valid?(password) and
                 String.length(password) >= 8 and String.trim(password) == password and
                 not String.contains?(password, ["\n", "\r", "\0"]) do
          raise "Expected a single password of 8+ characters, up to 72 bytes, without surrounding whitespace"
        end

        password

      {:error, _reason} ->
        raise "Cannot read #{variable}"
    end
  end

  defp create_first_admin(email, hashed_password) do
    # Serialize the check and insert even when two release nodes bootstrap at once.
    Repo.query!("LOCK TABLE users IN SHARE ROW EXCLUSIVE MODE")

    cond do
      Ash.exists?(Ash.Query.filter(User, is_admin == true or role == :admin), authorize?: false) ->
        {:error, :admin_exists}

      Ash.exists?(Ash.Query.filter(User, email == ^email), authorize?: false) ->
        {:error, :email_in_use}

      true ->
        attrs = %{
          email: email,
          hashed_password: hashed_password,
          display_name: "Administrator",
          status: :active,
          email_verified: true,
          email_verified_at: DateTime.utc_now(),
          role: :admin,
          is_admin: true
        }

        Ash.create(User, attrs, action: :seed_admin, authorize?: false)
    end
  end

  @doc """
  Returns the current migration status.
  """
  def migration_status do
    load_app()

    for repo <- repos() do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          IO.puts("\nMigration status for #{inspect(repo)}:")

          migrations = Ecto.Migrator.migrations(repo)

          for {status, version, name} <- migrations do
            status_str = if status == :up, do: "[✓]", else: "[ ]"
            IO.puts("  #{status_str} #{version} - #{name}")
          end
        end)
    end
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end

  defp seed_path(repo) do
    priv_dir = :code.priv_dir(@app) |> to_string()
    repo_underscore = repo |> Module.split() |> List.last() |> Macro.underscore()
    Path.join([priv_dir, repo_underscore, "seeds.exs"])
  end
end
