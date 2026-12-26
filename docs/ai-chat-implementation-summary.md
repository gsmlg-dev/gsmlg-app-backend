# AI Chat Implementation Summary

The authenticated admin UI uses Backplane for model discovery and inference.
Backplane handles provider routing and upstream credentials. Editing local
`ai_providers` rows or running legacy provider seeds does not change the chat
model list. For setup, see the [AI Chat quick start](./quickstart-ai-chat.md).

## Request paths

| Caller | Entry point | Authentication | Request handling |
| --- | --- | --- | --- |
| Admin browser | `/chat`, `/chat/:id` | Phoenix session | `ChatLive.Index` calls `AI.Client` directly |
| API client | `/api/v1/models`, `/api/v1/chat/completions`, `/api/v1/messages` | Local gateway API key | Controllers call `AI.Gateway` to apply key-specific restrictions |
| Admin application | Backplane `/v1/*` | Backplane bearer token if configured | `AI.BackplaneClient` sends HTTP requests via Req |

The [admin router](../apps/gsmlg_app_admin_web/lib/gsmlg_app_admin_web/router.ex)
also exposes API routes for embeddings, image generation, OCR and agents.
The gateway accepts a local API key via `Authorization: Bearer` or `x-api-key`.
A key needs the `models_list` scope to list models, and its model allowlist can
narrow the results. The browser uses its signed-in session for Chat.

## Backplane configuration

[Runtime configuration](../config/runtime.exs) reads `BACKPLANE_SERVER_URL`
(default `http://localhost:4220`) and `BACKPLANE_AUTH_TOKEN`, falling back to
`BACKPLANE_API_KEY` when the token variable is unset. Supply the API origin
without `/v1`.

The [configuration page](../apps/gsmlg_app_admin_web/lib/gsmlg_app_admin_web/live/ai_provider_live/config/index.ex)
at `/ai-provider/config` saves a shared `BackplaneConfig` record in
`ai_backplane_configs`. For normal requests, the HTTP client uses that saved
record first, including an explicitly cleared token. Saving with an empty
token field can persist the current environment token. If secrets should
remain in the environment, configure the connection there and leave the
database configuration unset.

## Chat lifecycle

1. [ChatLive](../apps/gsmlg_app_admin_web/lib/gsmlg_app_admin_web/live/chat_live/index.ex)
   loads `GET /v1/models` on mount and selects the first usable model.
   The [browser hook](../apps/gsmlg_app_admin_web/assets/js/app.js) restores
   `selected_provider_model` from localStorage. Exact IDs such as `qwen3:8b`
   take priority over the older `<provider-uuid>:<model-id>` format.
2. The first message creates a conversation for the current user. The LiveView
   saves each user message before sending the history and selected model to
   `POST /v1/chat/completions` with streaming enabled.
3. [AI.Client](../apps/gsmlg_app_admin/lib/gsmlg_app_admin/ai/client.ex) parses
   server-sent events into text and reasoning chunks. ChatLive tracks each
   async request by conversation ID and reference. Only the visible conversation
   receives live updates. Switching conversations within the LiveView lets a
   reply finish in its original thread. Deleting that thread cancels its task.
4. On success the LiveView saves the assistant message with the original model,
   elapsed time, estimated token count and estimated tokens per second. It
   uses `reasoning_content` when available and otherwise parses `<think>` tags.
   The displayed estimates are calculated from chunk lengths.

[BackplaneStream](../apps/gsmlg_app_admin/lib/gsmlg_app_admin/ai/backplane_stream.ex)
buffers partial server-sent events and checks for `[DONE]` on the OpenAI path
or `message_stop` on the Anthropic path. A connection closing before the
terminator is a failed stream. The API gateway relays complete frames, including
tool deltas, and collects usage from the upstream stream.

The agent chat endpoint sends one non-streaming request to Backplane. The
stored model and system prompt supply defaults. Requests for streaming or for
more than one iteration return HTTP 400. A configured tool list does not
indicate that the local endpoint executes a tool loop.

The API Usage page aggregates the last 24 hours and shows the latest 100
requests separately. New requests without token usage display as unknown.
Existing historical zero counts cannot be distinguished from reported zeros.

## Persistence

The [AI domain](../apps/gsmlg_app_admin/lib/gsmlg_app_admin/ai/ai.ex) uses Ash
and PostgreSQL. `conversations` records the user and title. `messages` stores
the conversation ID, role, content and metadata. Opening or deleting a
conversation in ChatLive checks its owner against the signed-in user.

For a new installation, [initialize the database and provision the first
administrator](../README.md#release-database-commands). The ordinary seeds
populate the app catalog. On older installations, manually change the old
seeded administrator password and rotate `TOKEN_SIGNING_SECRET`.

## Verification

Run the focused tests from the umbrella root with a configured test database.
They use test HTTP responses and require no live provider credentials.

```bash
mix test apps/gsmlg_app_admin/test/gsmlg_app_admin/ai/backplane_client_test.exs
mix test apps/gsmlg_app_admin/test/gsmlg_app_admin/ai/client_test.exs
mix test apps/gsmlg_app_admin/test/gsmlg_app_admin/ai/gateway_test.exs
mix test apps/gsmlg_app_admin_web/test/gsmlg_app_admin_web/live/chat_live_test.exs
```
