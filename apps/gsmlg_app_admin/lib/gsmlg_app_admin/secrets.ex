defmodule GsmlgAppAdmin.Accounts.Secrets do
  @moduledoc """
  Manages authentication secrets for the Accounts domain.

  This module provides secret management for AshAuthentication,
  including token signing secrets retrieved from application configuration.
  """
  use AshAuthentication.Secret

  def secret_for(
        [:authentication, :tokens, :signing_secret],
        GsmlgAppAdmin.Accounts.User,
        _opts,
        _context
      ) do
    Application.fetch_env(:gsmlg_app_admin, :token_signing_secret)
  end
end
