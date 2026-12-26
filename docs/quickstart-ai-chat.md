# AI Chat Quick Start Guide

## 1. Start the admin application

Follow the [development setup](./development.md#quick-start) to start PostgreSQL
and run `mix setup`. On a new database, [create the first administrator](./development.md#first-administrator).
There is no default sign-in password.

If the server is not already running, start it from the umbrella root.

```bash
mix phx.server
```

[Sign in](http://localhost:4153/sign-in) with your own account.

## 2. Connect Backplane

Configure at least one chat model and its upstream credentials in Backplane.
The admin application needs the Backplane API origin and, if required, a bearer
token. Choose one way to configure the connection.

- **Environment** — Set `BACKPLANE_SERVER_URL` (default `http://localhost:4220`)
  and supply `BACKPLANE_AUTH_TOKEN` through your secret manager before starting
  Phoenix. `BACKPLANE_API_KEY` is a fallback when the token variable is unset.
- **Admin UI** — Open [Backplane Config](http://localhost:4153/ai-provider/config),
  enter **Server Address** and **Auth Token**, then select **Save Config**.
  Saved settings take precedence over environment variables for requests.
  Leaving the token field blank retains the current token. Select **Clear auth
  token** to remove it.

Use the server origin without a `/v1` suffix. In Docker, use an address reachable
from the admin container. The application adds `/v1/models` and
`/v1/chat/completions` itself.

## 3. Start chatting

Open [AI Chat](http://localhost:4153/chat), select a **Backplane Model** and
send a message with **Ctrl+Enter** or **Cmd+Enter**. Start a **New Chat** or
switch conversations from the sidebar. Once a reply finishes, reopen the
conversation to check the saved history.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Cannot sign in | Confirm the account exists in the database used by the admin application. Bootstrap leaves existing passwords unchanged. |
| No Backplane Models Available | Check that the admin server can reach `GET /v1/models` and the response includes a `data` array with nonempty model IDs. Reload Chat after fixing the connection. |
| Token changes have no effect | Check the saved configuration first. If you use only environment variables, restart Phoenix after changing them. |
| Model appears but no reply arrives | Verify the selected model supports streaming via `POST /v1/chat/completions` and has valid upstream credentials in Backplane. |

See the [implementation summary](./ai-chat-implementation-summary.md) for
streaming, storage and the separate API gateway.
