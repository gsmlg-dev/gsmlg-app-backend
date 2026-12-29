# GSMLG mobile API v1

The optional native App connection uses one HTTPS origin. Configure the App with that origin alone. The client appends `/api/v1`. Existing Backplane and local providers can still be used independently.

## Deployment

Run the existing admin or combined release, including its database migrations. Use a dedicated mobile virtual host. The [Caddy configuration](../../deploy/mobile/Caddyfile) forwards only the documented App paths and strips cookies. It leaves the admin UI, LiveView and other gateway APIs off this host. See the [staging procedure](../../deploy/mobile/README.md) for deployment and end-to-end checks.

Restrict network access to the admin listener. Apply per-client limits at the trusted edge. The in-process password limiter counts the direct peer IP, so a shared reverse proxy shares the 30 attempts per minute budget. Do not trust client-supplied forwarding headers. Use a separate Backplane credential and restrict its upstream model and tool access. Global memories and system templates can affect every model request.

| Setting | Default | Purpose |
| --- | --- | --- |
| BACKPLANE_SERVER_URL | http://localhost:4220 | Upstream inference endpoint |
| BACKPLANE_AUTH_TOKEN | unset | Server-side credential, never sent to a device |
| MOBILE_REGISTRATION_ENABLED | false | Only the exact value `true` enables public registration |
| MOBILE_ALLOWED_MODELS | empty | Comma-separated model IDs for new accounts. Empty permits all upstream models |
| MOBILE_CHAT_MODELS | empty | Optional comma-separated Chat Completions model IDs to display in the App, intersected with the existing key permissions |
| MOBILE_OCR_MODEL | unset | Exact vision Chat model. Requires that model in the account allowlist and the OCR key scope |
| MOBILE_DNS_RESOLVER | unset | Numeric address of the dedicated public-view recursive resolver |
| MOBILE_DNS_PORT | 53 | UDP/TCP resolver port |
| MOBILE_IP_MMDB_PATH | unset | Absolute server-local City or Country database path, read at boot |
| ADMIN_BIND_IP | all interfaces | Bind to 127.0.0.1 for a co-located reverse proxy |
| MOBILE_RPM | 30 | New account requests per minute |
| MOBILE_RPD | 500 | New account requests per 24 hours |

Before enabling sign-up, set a model allowlist and a suitable quota. For a private deployment, restrict access to the HTTPS endpoint while enrolling initial accounts, then disable registration. Disabling registration preserves existing logins. The service does not verify email ownership or provide password recovery. Do not use an email address as proof of identity. Account key settings are copied at creation. Use the admin key controls to change an existing account's model limits or revoke access. The gateway's rolling request limits are per node and shared by an account's devices. Model discovery and WHOIS consume the same rate budget. Cumulative AI usage counters are maintained by the gateway and may update asynchronously. They are separate from the rolling rate limit.

## Wire contract

Send JSON request bodies, never credentials in URLs. Token responses are top-level objects containing `access_token`, `refresh_token`, `account_id`, `device_id`, `token_type` and `expires_in` in seconds. Store only in an origin-bound vault. Access tokens are valid for at most 15 minutes. Refresh rotates both credentials in one transaction, with a 30-day absolute lifetime per sign-in. Serialize refreshes and never replay a streamed generation. Every sign-in creates a device session. A mobile account has independent credentials and a dedicated internal owner for the existing gateway foreign keys. Its email and password cannot sign in to the console.

| Method | Resource under /api/v1 | Behavior |
| --- | --- | --- |
| GET | /config | Public API version and registration switch |
| POST | /auth/register | Email, password and device_name. Creates an account and signs in |
| POST | /auth/login | Same fields, creates a device for an existing account |
| POST | /auth/refresh | Accepts only the refresh_token from the body |
| POST | /auth/logout | Revokes the current device's token pair. Returns 204 |
| GET | /me | Mobile id, email and device_id |
| GET | /devices | Active devices owned by this account |
| POST | /devices | Updates device_name for the authenticated installation |
| DELETE | /devices/:id | Revokes one owned device. Returns 204 |
| GET | /capabilities | Services allowed to this account. Actual model availability depends on Backplane |
| GET | /usage | total_requests, total_tokens, rate_limit_rpm and rate_limit_rpd |
| GET | /lookup/whois?query=example.org | Opt-in remote lookup returning data with server and data per referral |
| POST | /lookup/dns | query and type in the body, returns a data array of A, AAAA, CNAME, MX, NS or TXT strings |
| POST | /lookup/ip | query in the body, returns selected MMDB fields in data, or null if absent |
| POST | /ocr | Mobile sessions send only image as a PNG or JPEG data URI. Returns content and usage |
| GET | /models | OpenAI-style model discovery filtered by account. Add ?api=chat_completions for the App picker |
| POST | /chat/completions, /messages | OpenAI Chat and Anthropic Messages with JSON or SSE |
| POST | /responses | Stateless OpenAI Responses with JSON or SSE |

Only the first four endpoints accept anonymous requests. Send `Authorization: Bearer <access_token>` for other requests. Existing API keys still work for the AI gateway and cannot access mobile-only resources. AI streams accept `Accept: text/event-stream` with JSON body `stream: true`. Validation errors before the stream starts are JSON. The Responses endpoint supports self-contained inputs and client-side function tools. It forces storage off and rejects stored conversation state, file references, background mode and previous_response_id. Send history explicitly. Retrieval and resuming stored streams are unavailable.

## Optional cloud tools

DNS, IP location and OCR are disabled by default. The App only shows tools present in the signed-in device's capabilities. Each submission uses the account's gateway rate limit. DNS/IP queries and images go in JSON bodies and are filtered from Phoenix parameter logs. Never enable request body capture at the edge. Existing local IP lookups and direct WHOIS remain independent.

* Use an isolated recursive resolver with no internal zones or search domains. The service accepts dotted ASCII names (use punycode for IDNs), one of six record types, a three-second timeout and up to 32 printable records. An empty answer or NXDOMAIN returns an empty array.
* Mount a trusted, read-only DB-IP City or Country MMDB up to 256 MiB. The companion App displays DB-IP attribution. Update the attribution before switching datasets. Replace it and restart to refresh. A missing or unusable database disables the tool. Network fetches and database redistribution are outside the release. Honor attribution requirements for your chosen dataset.
* Use a verified vision model that accepts inline images via Chat Completions. Set MOBILE_OCR_MODEL and include it in MOBILE_ALLOWED_MODELS before enrollment. Existing accounts need an explicit OCR scope and matching allowed model. Removing the setting disables mobile OCR immediately after restart. The server rejects remote URLs, extra prompt or model fields and input above 3 MiB decoded. It checks the media type and file signature. The model provider handles decoding. Treat uploaded images, metadata and extracted text as confidential. The existing API-key OCR contract is unchanged.
* The chat picker filter is a discovery hint. Permissions and account quotas remain controlled by the key. Models on the same Backplane can implement different protocols. Verify each configured Chat or Responses model individually.

## Acceptance checks

1. Run `mix test` with a dedicated test database. The mobile domain tests cover session lifetime, revocation and ownership. HTTP tests substitute deterministic upstream responses and WHOIS records.
2. In a restricted test environment, enable registration and create two test accounts from the App. Verify that the console cannot be accessed with App credentials. Disable registration and sign in on a second device.
3. Choose a permitted model. Send a streaming chat, then refresh usage on the other device. Check that a different account sees its own usage only.
4. Enable cloud WHOIS explicitly and query a public domain. Disable it to restore direct queries.
5. Revoke one device, then confirm that both its old access token and refresh token are refused while the other device remains signed in.
