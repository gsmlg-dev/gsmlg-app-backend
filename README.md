# GSMLG App Backend

A comprehensive Elixir umbrella application providing both public-facing services and administrative interfaces for the GSMLG platform.

## Architecture

This is an Elixir umbrella project consisting of multiple applications:

### Applications

- **`gsmlg_app`** - Core application providing shared services (pubsub, mailer)
- **`gsmlg_app_web`** - Public web interface with informational pages and WHOIS lookup API
- **`gsmlg_app_admin`** - Administrative backend using Ash framework for data management
- **`gsmlg_app_admin_web`** - Admin web interface with authentication and management UI
- **`gsmlg_app_component`** - Shared Phoenix components library

### Technology Stack

- **Elixir 1.18+** - Core language and OTP
- **Phoenix 1.8** - Web framework
- **Phoenix LiveView** - Real-time web UI
- **Ash Framework** - Data modeling and management
- **PostgreSQL** - Primary database (admin app)
- **Gaoxy (`gaoxy_http`)** - Phoenix HTTP and WebSocket server
- [**Duskmoon Phoenix**](https://github.com/duskmoon-dev/duskmoon-web) - Phoenix UI components and assets, pinned to the same Duskmoon Web 2.0 RC on Hex and npm
- **DuskmoonBundler** - Frontend asset bundling and Tailwind compilation
- **Swoosh** - Email library

## Features

### Public Interface (`gsmlg_app_web`)
- Informational pages (home, about, support)
- Apps listing and support/privacy information
- WHOIS lookup API for domains, IPs, and AS numbers
- Geographic mapping for clips

### Admin Interface (`gsmlg_app_admin_web`)
- User authentication and management
- Blog post management
- Administrative dashboard
- Ash-based data management
- [AI Chat](./docs/quickstart-ai-chat.md) and an API-key gateway backed by Backplane

## Supported Languages

| Locale | Language |
|--------|----------|
| `en` | English |
| `zh-Hans` | Chinese (Simplified) |
| `zh-Hant` | Chinese (Traditional) |
| `fr` | French |
| `es` | Spanish |
| `de` | German |
| `it` | Italian |
| `ja` | Japanese |

Default locale is `en`

## Prerequisites

- Elixir 1.18+
- Erlang/OTP 25+
- PostgreSQL 16+

Linux GNU asset builds with DuskMoon Bundler 10 require its Ubuntu 26.04
glibc baseline (2.43); see the [upstream platform requirement](https://github.com/duskmoon-dev/duskmoon-bundler/issues/9#issuecomment-6396025627).
The Dockerfile's Alpine builder uses the separate musl native artifacts.

## Installation

1. Clone the repository.

```bash
git clone https://github.com/gsmlg-dev/gsmlg-app-backend.git
cd gsmlg-app-backend
```

2. Start PostgreSQL and [configure the development database](./docs/development.md#environment-variables). Run the umbrella setup from the repository root.

```bash
mix setup
```

This installs dependencies, creates and migrates the database, seeds the app
catalog and builds both frontends. For a new database, [create the first
administrator](./docs/development.md#first-administrator) separately.

## Development

### Starting the Development Server

Start all applications:
```bash
mix phx.server
```

Open the [public site](http://localhost:4152) or [admin sign-in](http://localhost:4153/sign-in).
For separate deployments, choose a [release](#deployment).

### Available Commands

#### General Commands
- `mix format` - Format all code (including HEEx files)
- `mix test` - Run all tests
- `mix cmd mix test` - Run tests in all child apps
- `mix setup` - Setup dependencies and database for all apps

#### Asset Commands
- `mix assets.setup` - Install frontend dependencies
- `mix assets.build` - Build frontend assets
- `mix assets.deploy` - Build and minify assets for production

#### Database Commands (Admin App)
- `mix ecto.create` - Create database
- `mix ecto.migrate` - Run migrations
- `mix ecto.reset` - Drop and recreate database
- `mix ecto.setup` - Create, migrate, and seed database

#### Testing
- `mix test` - Run all tests
- `mix test apps/app_name/test/path/to_test.exs` - Run single test file
- `mix test apps/app_name/test/path/to_test.exs:line` - Run specific test line

## Configuration

Both web endpoints use `Gaoxy.PhoenixAdapter` from the published `gaoxy_http`
package (`~> 0.12`). Phoenix's `:websock_adapter` dependency is overridden with the
matching `gaoxy_websock_adapter` Hex package to support native WebSocket
upgrades. Each web app declares this pair; the umbrella root also keeps the
adapter override because its asset tooling pulls in Phoenix. Keep the root
override and both web apps' dependencies aligned when updating the server.

Each endpoint lists its existing `/live/websocket` socket in `websocket_paths`.
The listener continues to use the existing development ports (4152 public,
4153 admin) and production `PORT` / `ADMIN_PORT` settings, including the
production IPv6 wildcard bind. Phoenix still manages routing, sessions,
origin checks, and LiveView. HTTP/2 WebSocket extended CONNECT remains disabled
unless explicitly enabled in the listener configuration.

Both HTTP listeners retain the endpoints' 10 MiB request body limit. Each has
an explicit 32 MiB service admission byte budget to allow the body parser's
temporary copies; this budget is shared by active connections, not preallocated.

The admin HTTP listener sets `http_limits.stream_timeout: :infinity` so active
OpenAI and Anthropic SSE responses can continue until application completion.
The controllers retain their 120-second idle timeout. Ordinary responses keep
the finite request deadline; header acquisition, body reads, individual writes,
and server shutdown also retain their finite limits.

Configuration files are located in the `config/` directory:
- `config.exs` - Base configuration
- `dev.exs` - Development environment
- `prod.exs` - Production environment
- `runtime.exs` - Runtime configuration

### Environment Variables

`config/runtime.exs` requires nonblank values for the applications included
in each production release, including when running `eval` commands.

| Docker target | Mix release | Required variables | Listener defaults |
| --- | --- | --- | --- |
| `public` | `gsmlg_app` | `SECRET_KEY_BASE` | `PORT=4152` |
| `admin` | `gsmlg_app_admin` | `DATABASE_URL`, `ADMIN_SECRET_KEY_BASE`, `TOKEN_SIGNING_SECRET` | `ADMIN_PORT=4153` |
| `backend` | `gsmlg_app_backend` | All four variables above | Both listeners |

Generate independent keys with `mix phx.gen.secret` and supply them through
your deployment's secret manager. See the [development guide](./docs/development.md)
for local configuration and [AI Chat](./docs/quickstart-ai-chat.md) for
`BACKPLANE_SERVER_URL` and `BACKPLANE_AUTH_TOKEN`.

**Upgrading an existing deployment** — Manually rotate the previous
`TOKEN_SIGNING_SECRET` and change the password of any administrator created
with the old seed credentials. Coordinate the key change across all admin
instances and plan for users to sign in again. Upgrading, rerunning seeds
and bootstrapping leave existing credentials unchanged.

## Deployment

### Docker

Select a target explicitly. The last stage in `Dockerfile` builds the public
image by default. This example uses an exported `SECRET_KEY_BASE`.

```bash
docker build --target public -t gsmlg-app-public .
docker run --rm -p 4152:4152 -e SECRET_KEY_BASE gsmlg-app-public
```

The **Image Preflight** workflow builds all three targets on native AMD64 and
ARM64 runners. Run it manually or on pull requests that change release inputs.
It checks the loaded images by ID, rejects embedded runtime credentials, and
starts the default commands against temporary infrastructure. No application
images, Git tags or releases are published. Admin uses a custom port and
Backend checks both default listeners. Public reads its bundled catalog
without a database.

The **Release** workflow takes a Git revision and a version such as `1.2.0`.
It pins a commit for CI, tests, image builds and the Git tag. The workflow
pushes versioned images for `linux/amd64` and `linux/arm64`, verifies the
manifests, labels, pulls and startup, and tests migrations against temporary
PostgreSQL for admin and backend. Verification precedes promotion to the
`latest` tags and creation of the GitHub release.

| Target | GHCR repository | Tags for version `1.2.0` |
| --- | --- | --- |
| Backend | `ghcr.io/gsmlg-dev/gsmlg-app-backend` | `1.2.0`, `latest` |
| Admin | `ghcr.io/gsmlg-dev/gsmlg-app-backend` | `1.2.0-admin`, `latest-admin` |
| Public | `ghcr.io/gsmlg-dev/gsmlg-app-public` | `1.2.0`, `latest` |
| Public compatibility tags | `ghcr.io/gsmlg-dev/gsmlg-app-backend` | `1.2.0-public`, `latest-public` |

To pull the public image from GHCR, run `docker pull ghcr.io/gsmlg-dev/gsmlg-app-public:latest`.

### Releases

Build assets from the umbrella root, then run the release command for the
desired target.

```bash
export MIX_ENV=prod
mix deps.get
mix assets.setup
mix assets.deploy

mix release gsmlg_app_backend
mix release gsmlg_app_admin
mix release gsmlg_app
```

Run the following `bin/` commands from the release directory (`/app` in Docker)
with the [required variables](#environment-variables) set.

### Public App Catalog

To refresh the public catalog from the admin API, set `ADMIN_API_URL` to the
admin origin for the sync command. The public release reads a local snapshot
and can start independently of PostgreSQL and the admin service.

```bash
ADMIN_API_URL='https://admin.example.org' \
bin/gsmlg_app eval 'GsmlgAppWeb.Release.sync_apps_cache()'
```

### Release Database Commands

For the admin-only release, substitute `bin/gsmlg_app_admin` for `bin/gsmlg_app_backend`.

```bash
# Initialize a new database with create privileges and seed the app catalog
bin/gsmlg_app_backend eval 'GsmlgAppAdmin.Release.setup()'

# For an existing database, run pending migrations and check status
bin/gsmlg_app_backend eval 'GsmlgAppAdmin.Release.migrate()'
bin/gsmlg_app_backend eval 'GsmlgAppAdmin.Release.migration_status()'
```

`create()` and `seed()` are also available individually. To roll back to a
specific migration, use `GsmlgAppAdmin.Release.rollback(GsmlgAppAdmin.Repo, version)`.

### First Administrator

After migrations, run this once with your administrator email and a mounted
password file. Use one line of at least 8 characters and at most 72 bytes,
without surrounding whitespace. An optional final LF or CRLF is accepted.

```bash
BOOTSTRAP_ADMIN_EMAIL='admin@example.org' \
BOOTSTRAP_ADMIN_PASSWORD_FILE='/run/secrets/bootstrap_admin_password' \
bin/gsmlg_app_backend eval 'GsmlgAppAdmin.Release.bootstrap_admin()'
```

Remove the password mount after the command finishes. Bootstrap refuses to
create a user if any administrator exists or the email is already in use.
For Mix, see [development setup](./docs/development.md#first-administrator).

## Project Structure

```
├── apps/
│   ├── gsmlg_app/                 # Core application
│   ├── gsmlg_app_web/             # Public web interface
│   ├── gsmlg_app_admin/           # Admin backend
│   ├── gsmlg_app_admin_web/       # Admin web interface
│   └── gsmlg_app_component/       # Shared components
├── config/                        # Configuration files
├── rel/                          # Release configuration
└── .github/workflows/            # CI/CD workflows
```

## Contributing

1. Fork the repository
2. Create a feature branch
3. Make your changes
4. Run tests and ensure code formatting:
   ```bash
   mix format
   mix test
   ```
5. Submit a pull request

## License

This project is licensed under the MIT License.
