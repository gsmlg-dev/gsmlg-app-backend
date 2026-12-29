defmodule GsmlgAppAdmin.Mobile.Account do
  @moduledoc "App-only credentials and the account's shared gateway authorization."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "mobile_accounts" do
    field :email, :string
    field :hashed_password, :string, redact: true
    field :is_active, :boolean, default: true
    field :api_key_id, :binary_id
    timestamps(inserted_at: :created_at, updated_at: false, type: :utc_datetime_usec)
  end
end
