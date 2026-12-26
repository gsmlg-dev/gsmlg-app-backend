defmodule GsmlgAppAdmin.Accounts.Token do
  @moduledoc """
  The Token resource represents authentication tokens in the system.

  Tokens are used by AshAuthentication for:
  - User session management (login tokens)
  - Password reset functionality
  - Email verification

  Each token has a purpose, expiration time, and is associated with
  a user via the subject field.
  """
  use Ash.Resource,
    domain: GsmlgAppAdmin.Accounts,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshAuthentication.TokenResource],
    authorizers: [Ash.Policy.Authorizer]

  actions do
    defaults([:read, :create, :update, :destroy])
  end

  # The extension supplies the token fields and revocation actions used by
  # AshAuthentication.Jwt.verify/2. The existing tokens table matches them.
  policies do
    policy always() do
      description("""
      Allow Ash Authentication to manage tokens for user sessions.
      """)

      authorize_if(AshAuthentication.Checks.AshAuthenticationInteraction)
    end
  end

  postgres do
    table("tokens")
    repo(GsmlgAppAdmin.Repo)
  end

  resource do
    description("""
    Represents a token allowing a user to log in, reset their password, or confirm their email.
    """)
  end
end
