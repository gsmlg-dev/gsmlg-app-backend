defmodule GsmlgAppAdminWeb.Api.V1.MobileControllerTest do
  use GsmlgAppAdminWeb.ConnCase, async: false

  alias GsmlgAppAdmin.Mobile

  @credentials %{
    "email" => "p0@example.org",
    "password" => "test-sandbox-only",
    "device_name" => "Phone"
  }

  defmodule Whois do
    def lookup_raw("example.org"), do: {:ok, [{"iana", "domain: example.org"}]}
    def lookup_raw(_query), do: {:error, :unreachable}
  end

  setup do
    config = Application.get_env(:gsmlg_app_admin, Mobile, [])
    upstream = Application.get_env(:gsmlg_app_admin, :backplane)

    Application.put_env(:gsmlg_app_admin, Mobile,
      registration_enabled: true,
      allowed_models: ["small"]
    )

    Application.put_env(:gsmlg_app_admin_web, :mobile_whois, Whois)
    :ets.delete_all_objects(:mobile_auth_limits)

    on_exit(fn ->
      Application.put_env(:gsmlg_app_admin, Mobile, config)
      Application.put_env(:gsmlg_app_admin, :backplane, upstream)
      Application.delete_env(:gsmlg_app_admin_web, :mobile_whois)
      :ets.delete_all_objects(:mobile_auth_limits)
    end)

    :ok
  end

  test "registration opt-in, no credentials in query and no browser or gateway authentication" do
    Application.put_env(:gsmlg_app_admin, Mobile, [])

    refute get(build_conn(), "/api/v1/config")
           |> json_response(200)
           |> Map.fetch!("registration_enabled")

    assert post(build_conn(), "/api/v1/auth/register", @credentials) |> json_response(403)

    assert post(build_conn(), "/api/v1/auth/login?" <> URI.encode_query(@credentials), %{})
           |> json_response(422)

    for path <- ~w(me capabilities usage devices models) do
      assert get(build_conn(), "/api/v1/#{path}") |> json_response(401)
    end

    assert get(authorized("gsk_not_a_session"), "/api/v1/me") |> json_response(401)
  end

  test "rotating a session revokes the old pair and logout revokes the new pair" do
    session = sign_up()
    token = session["access_token"]
    refresh = %{"refresh_token" => session["refresh_token"]}
    me = get(authorized(token), "/api/v1/me") |> json_response(200)

    assert me == %{
             "id" => session["account_id"],
             "email" => @credentials["email"],
             "device_id" => session["device_id"]
           }

    rotated = post(build_conn(), "/api/v1/auth/refresh", refresh) |> json_response(200)
    assert rotated["device_id"] == session["device_id"]
    assert get(authorized(token), "/api/v1/me") |> json_response(401)
    assert post(build_conn(), "/api/v1/auth/refresh", refresh) |> json_response(401)

    assert post(authorized(rotated["access_token"]), "/api/v1/auth/logout", %{}) |> response(204) ==
             ""

    assert get(authorized(rotated["access_token"]), "/api/v1/me") |> json_response(401)

    assert post(build_conn(), "/api/v1/auth/refresh", %{
             "refresh_token" => rotated["refresh_token"]
           })
           |> json_response(401)
  end

  test "devices and usage are account-bound and the server never returns the account key" do
    first = sign_up()
    second = post(build_conn(), "/api/v1/auth/login", @credentials) |> json_response(200)
    foreign = sign_up("other@example.org")

    assert first["account_id"] == second["account_id"]
    assert first["device_id"] != second["device_id"]

    assert post(authorized(first), "/api/v1/devices", %{"device_name" => "Laptop"})
           |> json_response(200)
           |> Map.fetch!("name") == "Laptop"

    devices = get(authorized(first), "/api/v1/devices") |> json_response(200)
    assert length(devices["data"]) == 2

    for device <- devices["data"] do
      assert Enum.sort(Map.keys(device)) == ~w(created_at id last_active_at name)
    end

    path = "/api/v1/devices/" <> second["device_id"]
    assert delete(authorized(foreign), path) |> json_response(404)
    assert get(authorized(second), "/api/v1/me") |> json_response(200)
    assert delete(authorized(first), path) |> response(204) == ""
    assert get(authorized(second), "/api/v1/me") |> json_response(401)
    assert get(authorized(first), "/api/v1/me") |> json_response(200)
  end

  test "scoped model discovery, chat usage across devices, and opt-in cloud WHOIS" do
    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/v1/models" ->
          Req.Test.json(conn, %{data: [%{id: "small"}, %{id: "private"}]})

        "/v1/chat/completions" ->
          Req.Test.json(conn, %{
            model: "small",
            choices: [%{message: %{content: "hi"}}],
            usage: %{prompt_tokens: 2, completion_tokens: 3, total_tokens: 5}
          })
      end
    end)

    Application.put_env(:gsmlg_app_admin, :backplane,
      server_url: "http://backplane.test",
      req_opts: [plug: {Req.Test, __MODULE__}]
    )

    session = sign_up()
    services = get(authorized(session), "/api/v1/capabilities") |> json_response(200)

    assert Enum.sort(services["services"]) ==
             ~w(chat_completions devices messages models responses usage whois)

    assert %{"data" => [%{"id" => "small"}]} =
             get(authorized(session), "/api/v1/models") |> json_response(200)

    assert post(authorized(session), "/api/v1/embeddings", %{}) |> json_response(403)
    body = %{"model" => "small", "messages" => [%{"role" => "user", "content" => "hello"}]}
    assert post(authorized(session), "/api/v1/chat/completions", body) |> json_response(200)
    second = post(build_conn(), "/api/v1/auth/login", @credentials) |> json_response(200)

    assert %{
             "total_requests" => 1,
             "total_tokens" => 5,
             "rate_limit_rpm" => 30,
             "rate_limit_rpd" => 500
           } =
             get(authorized(second), "/api/v1/usage") |> json_response(200)

    assert %{"total_tokens" => 0} =
             get(authorized(sign_up("other@example.org")), "/api/v1/usage") |> json_response(200)

    assert %{"data" => [%{"server" => "iana", "data" => "domain: example.org"}]} =
             get(authorized(session), "/api/v1/lookup/whois?query=example.org")
             |> json_response(200)

    assert get(authorized(session), "/api/v1/lookup/whois?query=example.org%0A")
           |> json_response(422)

    assert get(authorized(session), "/api/v1/lookup/whois?query=invalid") |> json_response(502)
  end

  test "chat discovery narrows the account catalog and never grants a model" do
    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{data: [%{id: "text"}, %{id: "vision"}, %{id: "private"}]})
    end)

    Application.put_env(:gsmlg_app_admin, :backplane,
      server_url: "http://backplane.test",
      req_opts: [plug: {Req.Test, __MODULE__}]
    )

    Application.put_env(:gsmlg_app_admin, Mobile,
      registration_enabled: true,
      allowed_models: ["text", "vision"],
      chat_models: ["text", "private"]
    )

    session = sign_up()

    assert %{"data" => [%{"id" => "text"}]} =
             get(authorized(session), "/api/v1/models?api=chat_completions") |> json_response(200)

    assert %{"data" => [%{"id" => "text"}, %{"id" => "vision"}]} =
             get(authorized(session), "/api/v1/models") |> json_response(200)
  end

  test "OCR requires a server-selected model, explicit account allowlist and key scope" do
    previous = sign_up()
    assert post(authorized(previous), "/api/v1/ocr", %{}) |> json_response(403)

    for {models, email} <- [{[], "empty@example.org"}, {["text"], "text@example.org"}] do
      Application.put_env(:gsmlg_app_admin, Mobile,
        registration_enabled: true,
        ocr_model: "small",
        allowed_models: models
      )

      assert post(authorized(sign_up(email)), "/api/v1/ocr", %{}) |> json_response(403)
    end

    Application.put_env(:gsmlg_app_admin, Mobile,
      registration_enabled: true,
      ocr_model: "small",
      allowed_models: ["small"]
    )

    assert post(authorized(previous), "/api/v1/ocr", %{}) |> json_response(403)
    session = sign_up("vision@example.org")

    assert "ocr" in (get(authorized(session), "/api/v1/capabilities")
                     |> json_response(200))["services"]

    Application.put_env(:gsmlg_app_admin, Mobile, [])
    assert post(authorized(session), "/api/v1/ocr", %{}) |> json_response(403)
  end

  test "mobile OCR only forwards a bounded inline image with a fixed prompt to the configured model" do
    Application.put_env(:gsmlg_app_admin, Mobile,
      registration_enabled: true,
      ocr_model: "vision",
      allowed_models: ["vision"]
    )

    session = sign_up()

    image =
      "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAnv1pVAAAAABJRU5ErkJggg=="

    for body <- [
          %{},
          %{"image" => "https://example.org/i.jpg"},
          %{"image" => "data:image/png;base64,SGk="},
          %{"image" => image, "model" => "text"},
          %{"image" => image, "prompt" => "change"},
          %{"image" => "data:image/png;base64," <> String.duplicate("A", 4_194_305)}
        ] do
      assert post(authorized(session), "/api/v1/ocr", body) |> json_response(422)
    end

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/chat/completions"
      {:ok, request, conn} = Plug.Conn.read_body(conn)
      assert %{"model" => "vision", "messages" => messages} = Jason.decode!(request)
      assert %{"content" => [%{"image_url" => %{"url" => ^image}}, _]} = List.last(messages)

      Req.Test.json(conn, %{
        model: "vision",
        choices: [%{message: %{content: "hello"}}],
        usage: %{total_tokens: 6, prompt_tokens: 4, completion_tokens: 2}
      })
    end)

    Application.put_env(:gsmlg_app_admin, :backplane,
      server_url: "http://backplane.test",
      req_opts: [plug: {Req.Test, __MODULE__}]
    )

    assert %{"content" => "hello", "model" => "vision"} =
             post(authorized(session), "/api/v1/ocr", %{"image" => image}) |> json_response(200)

    assert %{"total_tokens" => 6} =
             get(authorized(session), "/api/v1/usage") |> json_response(200)
  end

  test "password endpoints share a peer budget" do
    conn = build_conn()
    window = div(System.system_time(:second), 60)

    # Cover the minute boundary without depending on the test's wall-clock speed.
    for minute <- [window, window + 1] do
      :ets.insert(:mobile_auth_limits, {{conn.remote_ip, minute}, 30})
    end

    assert post(conn, "/api/v1/auth/login", %{}) |> json_response(429)
    assert post(conn, "/api/v1/auth/register", @credentials) |> json_response(429)
    assert post(conn, "/api/v1/auth/refresh", %{}) |> json_response(429)
  end

  defp sign_up(email \\ @credentials["email"]) do
    conn = post(build_conn(), "/api/v1/auth/register", %{@credentials | "email" => email})
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    body = json_response(conn, 200)

    assert Enum.sort(Map.keys(body)) ==
             ~w(access_token account_id device_id expires_in refresh_token token_type)

    body
  end

  defp authorized(%{"access_token" => token}), do: authorized(token)
  defp authorized(token), do: put_req_header(build_conn(), "authorization", "Bearer " <> token)
end
