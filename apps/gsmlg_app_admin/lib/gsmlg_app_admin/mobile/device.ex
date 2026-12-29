defmodule GsmlgAppAdmin.Mobile.Device do
  @moduledoc "One independently revocable mobile sign-in with an absolute expiration."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "mobile_devices" do
    field :account_id, :binary_id
    field :name, :string
    field :access_digest, :binary, redact: true
    field :refresh_digest, :binary, redact: true
    field :access_expires_at, :utc_datetime_usec
    field :refresh_expires_at, :utc_datetime_usec
    field :last_active_at, :utc_datetime_usec
    timestamps(inserted_at: :created_at, updated_at: false, type: :utc_datetime_usec)
  end
end
