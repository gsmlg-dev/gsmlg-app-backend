# Deploying the App API

This profile uses the existing `gsmlg_app_admin` OTP release and PostgreSQL. A dedicated Caddy virtual host provides TLS and a small list of allowed API paths. The public-only release does not contain the gateway. See the [wire contract and optional tool settings](../../docs/mobile/README.md).

## Before rollout

1. Build the admin target from the revision containing the mobile API. Pin the image or release revision. Use a new staging database for the first run. Back up an existing database before upgrading.
2. Set `DATABASE_URL`, `ADMIN_SECRET_KEY_BASE` and `TOKEN_SIGNING_SECRET` through the deployment secret manager. Bind the admin listener using `ADMIN_BIND_IP=127.0.0.1` and `ADMIN_PORT=4153` when Caddy runs on the same host. In separate containers, keep the listener private on the service network and set `MOBILE_ADMIN_UPSTREAM` for Caddy. Do not publish the admin port externally.
3. Set `BACKPLANE_SERVER_URL` to the Backplane API origin or a named endpoint prefix such as `https://gateway.example.org/endpoints/mobile`. Omit the trailing `/v1`. Supply `BACKPLANE_AUTH_TOKEN` separately. The saved database configuration takes precedence over these two settings. Check it before changing the deployment. Give the dedicated client only the intended providers and models, with scopes `llm::models` and `llm::invoke`.
4. Set `MOBILE_ALLOWED_MODELS` before creating accounts. Use exact model IDs. Set `MOBILE_CHAT_MODELS` to a tested Chat Completions subset. The upstream catalog can contain aliases, Responses-only and audio models. Keep `MOBILE_REGISTRATION_ENABLED=false`. Leave optional DNS, IP and OCR disabled until their data sources and upstream permissions are verified.
5. Use an environment where Gaoxy can observe OS memory and any enforcing cgroup. If the listener opens but requests close, inspect the Gaoxy admission telemetry and the container's cgroup mount. Keep the resource checks enabled.

## Migration and private enrollment

From the unpacked admin release directory, run the following commands with the runtime environment configured. Set `MOBILE_ENROLL_EMAIL` and `MOBILE_ENROLL_PASSWORD_FILE` for the enrollment command only. Mount a single password from the secret manager with restricted read permissions. A trailing LF or CRLF is accepted. Use at least eight characters and no more than 72 UTF-8 bytes. Leading and trailing whitespace, embedded line breaks and NUL bytes are rejected.

```sh
bin/gsmlg_app_admin eval 'GsmlgAppAdmin.Release.migrate()'
bin/gsmlg_app_admin eval 'GsmlgAppAdmin.Release.enroll_mobile()'
bin/gsmlg_app_admin start
```

Enrollment creates a new mobile identity without a console login or device session. It refuses to replace an existing account. Skip enrollment for an existing account. Set `MOBILE_API_HOST` to the dedicated API hostname in the Caddy process environment. Validate the supplied [Caddyfile](Caddyfile), then include its virtual host in the deployment. Apply rate limits at the trusted edge. Never add the admin UI or browser socket to the App host.

## Live acceptance

Set `GSMLG_BACKEND_TEST_EMAIL` and `GSMLG_BACKEND_TEST_PASSWORD` through the test runner's secret manager. Use an idle, low-quota test account. With Python 3.10+ and a trusted HTTPS certificate, run from the repository root.

```sh
python3 deploy/mobile/acceptance.py --origin "$BACKEND_ORIGIN" --model "$CHAT_MODEL"
```

The default run performs one inference. Add `--responses-model "$RESPONSES_MODEL"` for two additional requests, JSON and SSE. Add `--ocr` to send a synthetic, one-pixel image to the configured vision model. It checks transport only. Upstream fees and quotas apply. The test checks the edge boundary, device login and token rotation, model discovery, stream termination, token accounting, logout and rejection of both old credentials. It never follows redirects, prints credentials or displays response text. The account itself is retained. On interruption, revoke the temporary device using another signed-in device.

Use `--dns NAME EXPECTED_IPV4` for a stable public A record and `--ip ADDRESS EXPECTED_COUNTRY` for an address with a known two-letter country code in the mounted MMDB. Each option requires the matching capability and checks the returned value before starting inference. Choose public, non-sensitive inputs because command line arguments can appear in logs.

For Android, run the device acceptance procedure in the companion App repository. Verify OCR accuracy separately with a non-sensitive image containing known text.

## Rollback

Remove the mobile virtual host from service first. Revert to the previous pinned release and keep the additive mobile tables intact. No automatic reversal of identity or usage data is performed. Disable optional services by unsetting their configuration and restarting. Revoke affected keys or device sessions separately if necessary. Changing enrollment defaults does not rewrite existing account permissions.
