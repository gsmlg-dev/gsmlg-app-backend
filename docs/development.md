# Development Setup Guide

This guide will help you set up a development environment for the GSMLG Platform Backend.

## Prerequisites

- **Elixir 1.18+** (CI runs Elixir 1.18 and Erlang/OTP 28)
- **PostgreSQL 16+**
- **Git**

## Quick Start

Start PostgreSQL and configure the development and test databases as described
below. Run the umbrella commands from the repository root.

```bash
git clone https://github.com/gsmlg-dev/gsmlg-app-backend.git
cd gsmlg-app-backend
mix setup
mix phx.server
```

`mix setup` fetches dependencies, installs frontend dependencies, runs
`mix ecto.setup` and builds assets. The database seed populates the app catalog.
[Provision the first administrator](#first-administrator) separately.

## Environment Variables

Export variables in your shell before running Mix. `devenv.nix` configures
PostgreSQL 14 on a Unix socket with development and test databases. Run
`devenv up postgres` and enter `devenv shell` in a second terminal to use it.

| Variable | Local use |
| --- | --- |
| `DATABASE_URL` | Development PostgreSQL URL for `gsmlg_app_admin_dev` |
| `DATABASE_URL_TEST` | Separate test PostgreSQL URL for `gsmlg_app_admin_test` |
| `PGHOST`, `PGPORT` | PostgreSQL socket directory and port for devenv. For TCP, unset `PGHOST` and put the host and port in the URL. |
| `SECRET_KEY_BASE_WEB`, `SECRET_KEY_BASE_ADMIN` | Optional overrides for the development Phoenix endpoints |
| `TOKEN_SIGNING_SECRET` | Optional development override for AshAuthentication |
| `BACKPLANE_SERVER_URL`, `BACKPLANE_AUTH_TOKEN` | [AI Chat connection](./quickstart-ai-chat.md) before a configuration is saved |

### First Administrator

On a freshly migrated database, supply a private password file outside the
repository and your email for a single invocation. The file must contain one
password of at least 8 characters and at most 72 bytes without surrounding
whitespace. A final LF or CRLF is optional.

```bash
BOOTSTRAP_ADMIN_EMAIL='admin@example.org' \
BOOTSTRAP_ADMIN_PASSWORD_FILE="$HOME/.secrets/gsmlg-admin-password" \
mix run -e 'GsmlgAppAdmin.Release.bootstrap_admin()'
```

Remove the temporary file after saving the password in your password manager.
The standalone `apps/gsmlg_app_admin/priv/repo/seeds_admin_user.exs` script
calls the same function. Both entry points fail if an administrator exists
or another account uses the email. Existing users are left unchanged.

## Development Workflow

### Running Applications

`mix phx.server` serves the [public site](http://localhost:4152) and
[admin sign-in](http://localhost:4153/sign-in). Follow the
[AI Chat quick start](./quickstart-ai-chat.md) to connect Backplane.

### Database Management

```bash
mix ecto.create          # Create database
mix ecto.migrate         # Run migrations
mix ecto.rollback        # Rollback last migration
mix ecto.reset          # Drop and recreate database
mix ecto.setup          # Create, migrate, and seed database
```

### Code Quality

```bash
mix format             # Format all code including HEEx files
mix test               # Run all tests
mix test --trace       # Run tests with detailed output
mix deps.clean --build # Clean and rebuild dependencies
```

### Frontend Assets

```bash
mix assets.setup       # Install frontend dependencies
mix assets.build       # Build assets for development
mix assets.deploy      # Build and minify for production
```

## Development Tools

### LiveDashboard
Access Phoenix LiveDashboard at: http://localhost:4153/dev/dashboard

### Email Preview
Access Swoosh mailbox preview at: http://localhost:4153/dev/mailbox

## Project Structure

```
gsmlg-app-backend/
├── apps/
│   ├── gsmlg_app/              # Core shared services
│   │   └── lib/
│   │       └── gsmlg_app/
│   │           ├── mailer.ex   # Email functionality
│   │           └── ...
│   ├── gsmlg_app_web/          # Public web interface (port 4152)
│   │   └── lib/
│   │       └── gsmlg_app_web/
│   │           ├── endpoint.ex
│   │           ├── router.ex
│   │           └── ...
│   ├── gsmlg_app_admin/        # Admin backend using Ash
│   │   └── lib/
│   │       └── gsmlg_app_admin/
│   │           └── accounts/
│   │               └── user/
│   │                   └── user.ex  # User resource
│   ├── gsmlg_app_admin_web/     # Admin web interface (port 4153)
│   │   └── lib/
│   │       └── gsmlg_app_admin_web/
│   │           ├── live/
│   │           │   └── user_management_live/
│   │           └── ...
│   └── gsmlg_app_component/     # Shared components
├── config/                     # Configuration files
├── priv/                       # Private files
└── test/                       # Test files
```

## Testing

### Running Tests

```bash
# Run all tests
mix test

# Run tests for specific app
mix test apps/gsmlg_app_admin/test/

# Run specific test file
mix test apps/gsmlg_app_admin/test/gsmlg_app_admin/accounts/user_test.exs

# Run specific test line
mix test apps/gsmlg_app_admin/test/gsmlg_app_admin/accounts/user_test.exs:25
```

### Test Coverage

```bash
# Generate test coverage report
mix test --cover

# View coverage details
open cover/excoveralls.html
```

## Common Issues

### Database Connection Issues

1. Ensure PostgreSQL is running.
2. Check `DATABASE_URL` or `DATABASE_URL_TEST` and verify the role can access the target database.
3. For devenv, check that `PGHOST` points to the socket directory and `PGPORT` matches the socket filename.

### Port Already in Use

```bash
# Find process using port 4152 or 4153
lsof -i :4152
lsof -i :4153
```

If another `mix phx.server` is already running, use that server or stop it
from its original terminal before restarting.

### Asset Build Issues

```bash
# Reinstall frontend dependencies and rebuild both apps
mix assets.setup
mix assets.build
```

## Production Deployment

See the [release build and initialization commands](../README.md#deployment)
for the three Docker targets and Mix releases. Set `MIX_ENV=prod` for release
builds. Inject these variables at runtime, including for release `eval` tasks.

- Public needs `SECRET_KEY_BASE` and listens on `PORT` (default 4152).
- Admin needs `DATABASE_URL`, `ADMIN_SECRET_KEY_BASE` and `TOKEN_SIGNING_SECRET`
  and listens on `ADMIN_PORT` (default 4153). `POOL_SIZE` defaults to 10.
- The full backend requires both sets of variables.

Generate each secret separately with `mix phx.gen.secret` and store it in
your deployment's secret manager. The development Phoenix key names differ
from the production names.

**Existing deployments** — Manually change the old seeded administrator's
password and rotate `TOKEN_SIGNING_SECRET` across all admin instances.
Tokens signed with the previous secret will need to be reissued. Database
setup, migrations and bootstrap do not rotate credentials.

## Contributing

1. Fork the repository
2. Create a feature branch: `git checkout -b feature-name`
3. Make your changes
4. Run tests: `mix test`
5. Format code: `mix format`
6. Commit changes: `git commit -m "Add feature"`
7. Push to branch: `git push origin feature-name`
8. Open a Pull Request

## Code Style

- Follow Elixir conventions
- Use `mix format` for code formatting
- Write tests for new functionality
- Add module documentation (`@moduledoc`)
- Use meaningful variable and function names
- Keep functions small and focused

## Getting Help

- Check the [Phoenix documentation](https://hexdocs.pm/phoenix/overview.html)
- Check the [Ash Framework documentation](https://hexdocs.pm/ash/overview.html)
- Review existing code for patterns
- Ask questions in team channels
