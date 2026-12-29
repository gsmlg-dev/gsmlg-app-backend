defmodule GsmlgAppAdmin.Repo.Migrations.AddMobileAccounts do
  @moduledoc "Separates app credentials from console users and binds a token pair to each device."

  use Ecto.Migration

  def change do
    create table(:mobile_accounts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :email, :citext, null: false
      add :hashed_password, :text, null: false
      add :is_active, :boolean, default: true, null: false
      add :api_key_id, references(:ai_api_keys, type: :uuid, on_delete: :delete_all), null: false
      timestamps(inserted_at: :created_at, updated_at: false, type: :utc_datetime_usec)
    end

    create unique_index(:mobile_accounts, [:email])
    create unique_index(:mobile_accounts, [:api_key_id])

    create table(:mobile_devices, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :account_id, references(:mobile_accounts, type: :uuid, on_delete: :delete_all),
        null: false

      add :name, :string, size: 100, null: false
      add :access_digest, :binary, null: false
      add :refresh_digest, :binary, null: false
      add :access_expires_at, :utc_datetime_usec, null: false
      add :refresh_expires_at, :utc_datetime_usec, null: false
      add :last_active_at, :utc_datetime_usec, null: false
      timestamps(inserted_at: :created_at, updated_at: false, type: :utc_datetime_usec)
    end

    create unique_index(:mobile_devices, [:access_digest])
    create unique_index(:mobile_devices, [:refresh_digest])
    create index(:mobile_devices, [:account_id, :refresh_expires_at])
  end
end
