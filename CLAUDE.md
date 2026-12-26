# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Elixir umbrella project for the GSMLG platform backend. Phoenix 1.8 + LiveView 1.2 + Ash Framework 3.x. See `AGENTS.md` for full command reference and code style guidelines.

## Applications

- **`gsmlg_app`** - Core shared services (pubsub, mailer) - port 4152
- **`gsmlg_app_web`** - Public web interface (apps listing, WHOIS API, static pages)
- **`gsmlg_app_admin`** - Admin backend: Ash domains, resources, business logic
- **`gsmlg_app_admin_web`** - Admin web interface with auth (port 4153)
- **`gsmlg_app_component`** - Shared Phoenix components

## Essential Commands

```bash
mix setup                    # Dependencies + database for all apps
mix phx.server               # Start all (public:4152, admin:4153)
mix format                   # Format all code including HEEx
mix test                     # Run all tests
mix test apps/gsmlg_app_admin/test/path_test.exs:25  # Single test line
mix lint                     # Credo + Dialyzer across all apps
mix compile --warnings-as-errors  # CI enforces this — fix all warnings
mix format --check-formatted     # CI enforces this — run mix format before pushing
mix credo --strict               # CI enforces this — fix all Credo warnings
mix dialyzer --halt-exit-status  # CI enforces this — fix all Dialyzer warnings
```

CI checks compilation, formatting, Credo, Dialyzer and the release image verification script. The Test workflow runs the umbrella tests against PostgreSQL 16.

## Technology Stack

- Elixir 1.18+ / Erlang/OTP 28 + Phoenix 1.8 + LiveView 1.2
- Ash Framework 3.x with AshPostgres + AshAuthentication
- PostgreSQL (UUID primary keys), Gaoxy HTTP server
- DuskmoonBundler + Tailwind CSS + @duskmoon-dev/core for frontend assets
- ETS for sessions, PostgreSQL for persistent data

## Ash Framework Domains

Four domains in `apps/gsmlg_app_admin/lib/gsmlg_app_admin/`:

1. **`Accounts`** - Users + Tokens. AshAuthentication with password strategy + JWT. Roles: `:admin`, `:user`, `:moderator`. Custom actions: `:admin_create`, `:seed_admin`.
2. **`AI`** - Conversations, messages, Backplane configuration, API keys and agents. Backplane owns model routing and upstream provider credentials.
3. **`Apps`** - App + StoreLink. Soft delete pattern (`is_active` flag). Manual ordering via `display_order`. Platforms: ios/android/macos/windows/linux.
4. **`Blog`** - Post resource.

Domain functions wrap Ash queries with `authorize?: false`. Use `!` bang variants in controllers/LiveViews (e.g., `get_app!/1`).

## Authentication Architecture

**Admin app three-tier auth:**
1. **Browser pipeline**: Session + `AshAuthentication.Plug.load_from_session` + custom `SessionUser` plug
2. **Controller routes**: `[:browser, :require_auth]` pipeline → redirects to `/sign-in?return_to=<path>`
3. **LiveView routes**: `live_session :authenticated` with `on_mount: :live_user_required`

Session management uses ETS (not database-backed). Token strategy uses `:unsafe` session identifier.

**Sign-in flow**: Protected route → `RequireAuth` redirects → `StoreReturnTo` captures return path in session → user signs in → `AuthController.success/4` redirects back.

## LiveView Modal CRUD Pattern

Standard pattern used across apps management, user management, provider settings:

```
Router:  live "/things",         ThingLive.Index, :index
         live "/things/new",     ThingLive.Index, :new
         live "/things/:id/edit", ThingLive.Index, :edit
```

- **Index LiveView**: Loads data in `mount`, routes actions via `handle_params` → `apply_action`
- **Form LiveComponent**: Receives `action` + `patch` path. On save, sends `{__MODULE__, {:saved, record}}` to parent
- **Modal display**: `<.dm_modal :if={@live_action in [:new, :edit]}>`
- **CRITICAL**: Links to modal routes MUST use `patch=` not `navigate=`. `navigate` remounts the LiveView and breaks the modal pattern.

## UI Library

Both web apps use Duskmoon Web 2.0 RC. Keep `duskmoon_phoenix` and the npm Duskmoon packages pinned to the same release. Follow the `duskmoon-phoenix` skill for components, hooks and asset imports.

Use `DuskmoonPhoenix.Component` for HEEx and Duskmoon as the sole CSS component library. The stylesheets import `duskmoon_phoenix/css` for component styles and both themes. The `@duskmoon-dev/core/plugin` registers tokens for application Tailwind utilities.

**Component conventions:**
- Phoenix components prefixed with `.dm_` (e.g., `.dm_modal`, `.dm_mdi`)
- Icons: `.dm_mdi name="icon-name"` (Material Design Icons), `.dm_bsi name="icon-name"` (Bootstrap Icons)
- CSS classes follow daisyui-like conventions (`btn-primary`, `badge-success`, `card`, `tabs-boxed`)
- Custom web components: `<el-dm-markdown>` (markdown rendering), `<thinking-box>` (collapsible reasoning)

### Reporting issues or feature requests

Follow the upstream dependency policy in `AGENTS.md` for issues with Phoenix, Core, Elements and CSS Art packages from Duskmoon Web. [Duskmoon Web issues](https://github.com/duskmoon-dev/duskmoon-web/issues)

## Apps Management: Dual-Layer Cache

Admin CRUD → Public API → Public Web binary cache:
1. Admin manages apps via Ash resources (LiveView CRUD)
2. Public API at `/api/apps` (unauthenticated) returns active apps as JSON
3. `GsmlgAppWeb.AppsCache` syncs from admin API → writes `priv/apps_cache.bin` (Erlang binary term file)
4. Public web reads cache file to render apps listing

## Chat/AI Streaming Architecture

1. `ChatLive.Index` loads `GET /v1/models` via `GsmlgAppAdmin.AI.Client`. Preserve the full model ID, including colons, in `selected_provider_model` in localStorage.
2. The LiveView saves the user message and uses `start_async` to stream `POST /v1/chat/completions` through Backplane. Match chunks and completion by conversation ID and request reference.
3. Only the active conversation drives the UI. Persist replies to the original conversation with the model captured at send time, estimated token count and timing. Parse `reasoning_content` or fall back to `<think>` tags.
4. API clients use the separate `/api/v1` gateway with local API keys, scopes and model restrictions. See the [AI Chat implementation](docs/ai-chat-implementation-summary.md).

## Development Environment (Nix)

`devenv.nix` provides PostgreSQL 14 over a Unix socket, creates `gsmlg_app_admin_dev` and `gsmlg_app_admin_test`, and sets `DATABASE_URL`, `DATABASE_URL_TEST`, `PGHOST` and `PGPORT` for local Mix commands.

`mix setup` and `GsmlgAppAdmin.Release.setup()` seed the app catalog. [First administrator bootstrap](docs/development.md#first-administrator) is a separate one-time operation after migrations. Pass `BOOTSTRAP_ADMIN_EMAIL` and `BOOTSTRAP_ADMIN_PASSWORD_FILE` only to `GsmlgAppAdmin.Release.bootstrap_admin()`. It refuses to overwrite users or add a second administrator.

## Docker Multi-Stage Builds

Choose `--target backend`, `--target admin` or `--target public` (default). For production Mix releases, set `MIX_ENV=prod`. The [Release workflow](.github/workflows/release.yml) pins the source commit and runs CI and tests before building images. Image verification includes both architectures, migrations for database-backed targets and startup checks before `latest` promotion and GitHub release creation.

## Environment Variables (Production)

- `gsmlg_app` requires `SECRET_KEY_BASE`. `PORT` defaults to 4152.
- `gsmlg_app_admin` requires `DATABASE_URL`, `ADMIN_SECRET_KEY_BASE` and `TOKEN_SIGNING_SECRET`. `ADMIN_PORT` defaults to 4153.
- `gsmlg_app_backend` requires both sets. Release `eval` commands read the same [runtime configuration](config/runtime.exs).
- Backplane uses `BACKPLANE_SERVER_URL` (default `http://localhost:4220`) and `BACKPLANE_AUTH_TOKEN` (fallback `BACKPLANE_API_KEY`). Saved `/ai-provider/config` values take precedence for requests.

Existing deployments must manually rotate the previous signing secret and change any password from the old administrator seed. [Deployment instructions](README.md#deployment) cover database initialization and bootstrap.

## Router Organization

**Admin routes** (`apps/gsmlg_app_admin_web/lib/gsmlg_app_admin_web/router.ex`):
- Public: `/sign-in`, `/register`, `/reset`, `/api/apps`
- Protected (controller): under `[:browser, :require_auth]`
- Protected (LiveView): under `live_session :authenticated` with `on_mount` guards
- AI Chat uses `/chat` and `/chat/:id`. Backplane settings live at `/ai-provider/config`.

**Public routes** (`apps/gsmlg_app_web/lib/gsmlg_app_web/router.ex`):
- No authentication. Static pages, `/apps`, `/lookup/*` WHOIS API

## Feature Specs

Feature planning documents live in `specs/` with numbered directories (e.g., `specs/001-ai-provider-settings/`). Each contains `spec.md`, `plan.md`, `tasks.md`, `data-model.md`, `research.md`, and `checklists/`. These are design artifacts, not runtime code.
