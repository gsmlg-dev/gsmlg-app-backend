defmodule GsmlgAppAdminWeb.Api.V1.ControllerTest do
  @moduledoc """
  Integration tests for API v1 controllers verifying scope checking and halt behaviour.

  Creates real users and API keys in the database, then hits the full HTTP stack
  (including ApiKeyAuth) to verify controllers enforce scope requirements and halt on 403.
  """

  use GsmlgAppAdminWeb.ConnCase

  alias GsmlgAppAdmin.AI.ApiKey
  alias GsmlgAppAdmin.AI.ApiUsageLog
  alias GsmlgAppAdminWeb.Api.V1.ChatCompletionsController

  defmodule DisconnectedClient do
    def send_chunked(payload, 200, _headers), do: {:ok, nil, payload}
    def chunk(_payload, _frame), do: {:error, :closed}
  end

  setup do
    original_backplane = Application.get_env(:gsmlg_app_admin, :backplane, [])
    stub = :"api_v1_backplane_#{System.unique_integer([:positive])}"

    Req.Test.stub(stub, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/v1/models"} ->
          Req.Test.json(conn, %{
            "object" => "list",
            "data" => [%{"id" => "gpt-4o", "object" => "model"}]
          })

        {"POST", "/v1/chat/completions"} ->
          Req.Test.json(conn, %{
            "model" => "gpt-4o",
            "choices" => [%{"message" => %{"content" => "Backplane chat response"}}],
            "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 2, "total_tokens" => 3}
          })

        {"POST", "/v1/messages"} ->
          Req.Test.json(conn, %{
            "model" => "claude-sonnet-4-20250514",
            "content" => [%{"type" => "text", "text" => "Backplane message response"}],
            "usage" => %{"input_tokens" => 1, "output_tokens" => 2}
          })

        {"POST", "/v1/images/generations"} ->
          Req.Test.json(conn, %{
            "created" => 1_234_567_890,
            "data" => [%{"url" => "https://example.com/image.png"}]
          })

        _ ->
          conn
          |> Plug.Conn.put_status(404)
          |> Req.Test.json(%{"error" => %{"message" => "Unhandled Backplane test path"}})
      end
    end)

    Application.put_env(
      :gsmlg_app_admin,
      :backplane,
      Keyword.merge(original_backplane || [],
        server_url: "http://backplane.test",
        req_opts: [plug: {Req.Test, stub}]
      )
    )

    on_exit(fn ->
      Application.put_env(:gsmlg_app_admin, :backplane, original_backplane)
    end)

    {:ok, stub: stub}
  end

  defp create_user do
    uid = :erlang.unique_integer([:positive])

    {:ok, user} =
      GsmlgAppAdmin.Accounts.User
      |> Ash.Changeset.for_create(:admin_create, %{
        email: "apitest#{uid}@example.com",
        password: "StrongPass123!"
      })
      |> Ash.create(authorize?: false)

    user
  end

  defp create_api_key(scopes) do
    user = create_user()

    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(:create, %{
        name: "test-key-#{:erlang.unique_integer([:positive])}",
        scopes: scopes,
        is_active: true,
        user_id: user.id
      })
      |> Ash.create(authorize?: false)

    {api_key.__raw_key__, api_key}
  end

  defp create_api_key_with_allowed_models(scopes, allowed_models) do
    user = create_user()

    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(:create, %{
        name: "test-key-#{:erlang.unique_integer([:positive])}",
        scopes: scopes,
        allowed_models: allowed_models,
        is_active: true,
        user_id: user.id
      })
      |> Ash.create(authorize?: false)

    {api_key.__raw_key__, api_key}
  end

  # ── ChatCompletionsController ──────────────────────────────────────────────

  describe "POST /api/v1/chat/completions" do
    test "returns 403 and halts when api_key lacks chat_completions scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:images])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{"messages" => []})

      assert conn.status == 403
      assert conn.halted
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "chat_completions"
    end

    test "returns 400 when model is missing", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["message"] =~ "model"
    end

    test "returns 400 when messages array is empty", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "gpt-4o",
          "messages" => []
        })

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["message"] =~ "messages"
    end

    test "proceeds past scope check when chat_completions scope present", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "gpt-4o",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      refute conn.status == 403
    end

    test "proxies unknown local models to Backplane", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "nonexistent-model-xyz",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "stream" => false
        })

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)

      assert body["choices"] |> List.first() |> get_in(["message", "content"]) ==
               "Backplane chat response"
    end

    test "returns 403 when model is not in allowed_models", %{conn: conn} do
      {raw_key, _} = create_api_key_with_allowed_models([:chat_completions], ["gpt-4o"])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "gpt-4-turbo",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 403
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "gpt-4-turbo"
    end
  end

  # ── MessagesController ─────────────────────────────────────────────────────

  describe "POST /api/v1/messages" do
    test "returns 400 when model is missing", %{conn: conn} do
      {raw_key, _} = create_api_key([:messages])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["message"] =~ "model"
    end

    test "returns 400 when messages array is empty", %{conn: conn} do
      {raw_key, _} = create_api_key([:messages])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => "claude-sonnet-4-20250514",
          "messages" => []
        })

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["message"] =~ "messages"
    end

    test "returns 403 and halts when api_key lacks messages scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{"messages" => []})

      assert conn.status == 403
      assert conn.halted
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "messages"
    end

    test "proceeds past scope check when messages scope present", %{conn: conn} do
      {raw_key, _} = create_api_key([:messages])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => "claude-sonnet-4-20250514",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      refute conn.status == 403
    end

    test "proxies unknown local models to Backplane", %{conn: conn} do
      {raw_key, _} = create_api_key([:messages])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => "nonexistent-model-xyz",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "stream" => false
        })

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["content"] == [%{"text" => "Backplane message response", "type" => "text"}]
    end

    test "returns 403 when model is not in allowed_models", %{conn: conn} do
      {raw_key, _} = create_api_key_with_allowed_models([:messages], ["claude-3-5-sonnet"])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => "claude-opus-4-0",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "stream" => false
        })

      assert conn.status == 403
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "claude-opus-4-0"
    end

    test "does not crash when content block is missing 'text' key", %{conn: conn} do
      # Tests extract_text_from_blocks/1 nil-safety: block["text"] || "" fallback
      {raw_key, _} = create_api_key([:messages])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => "claude-sonnet-4-20250514",
          "messages" => [
            %{
              "role" => "user",
              "content" => [%{"type" => "text"}, %{"type" => "text", "text" => "hello"}]
            }
          ]
        })

      refute conn.status == 403
    end
  end

  # ── ImagesController ───────────────────────────────────────────────────────

  describe "POST /api/v1/images/generations" do
    test "returns 403 and halts when api_key lacks images scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/images/generations", %{"prompt" => "a cat"})

      assert conn.status == 403
      assert conn.halted
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "images"
    end

    test "returns 400 when model is missing", %{conn: conn} do
      {raw_key, _} = create_api_key([:images])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/images/generations", %{"prompt" => "a cat"})

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["message"] =~ "model"
      assert body["error"]["type"] == "invalid_request_error"
    end

    test "proxies image generation to Backplane", %{conn: conn} do
      {raw_key, _} = create_api_key([:images])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/images/generations", %{
          "model" => "dall-e-3",
          "prompt" => "a cat"
        })

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert [%{"url" => "https://example.com/image.png"}] = body["data"]
    end
  end

  # ── OcrController ─────────────────────────────────────────────────────────

  describe "POST /api/v1/ocr" do
    test "returns 403 and halts when api_key lacks ocr scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/ocr", %{"model" => "gpt-4o"})

      assert conn.status == 403
      assert conn.halted
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "ocr"
    end
  end

  # ── ModelsController ──────────────────────────────────────────────────────

  describe "GET /api/v1/models" do
    test "returns 403 and halts when api_key lacks models_list scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/v1/models")

      assert conn.status == 403
      assert conn.halted
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "models_list"
    end

    test "returns model list when scope is present", %{conn: conn} do
      {raw_key, _} = create_api_key([:models_list])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/v1/models")

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["object"] == "list"
      assert is_list(body["data"])
    end
  end

  # ── AgentController ────────────────────────────────────────────────────────

  describe "GET /api/v1/agents" do
    test "returns 403 and halts when api_key lacks agents scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/v1/agents")

      assert conn.status == 403
      assert conn.halted
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "permission_error"
      assert body["error"]["message"] =~ "agents"
    end

    test "proceeds past scope check when agents scope present", %{conn: conn} do
      {raw_key, _} = create_api_key([:agents])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/v1/agents")

      refute conn.status == 403
    end
  end

  describe "GET /api/v1/agents/:agent_slug" do
    test "returns 403 and halts when api_key lacks agents scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/v1/agents/my-agent")

      assert conn.status == 403
      assert conn.halted
    end

    test "returns 404 when agent slug does not exist", %{conn: conn} do
      {raw_key, _} = create_api_key([:agents])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/v1/agents/nonexistent-agent")

      assert conn.status == 404
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "not_found_error"
    end
  end

  describe "GET /api/v1/agents/:agent_slug/tools" do
    test "returns 403 when api_key lacks agents scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/v1/agents/my-agent/tools")

      assert conn.status == 403
      assert conn.halted
    end

    test "returns 404 when agent does not exist", %{conn: conn} do
      {raw_key, _} = create_api_key([:agents])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> get("/api/v1/agents/nonexistent-agent/tools")

      assert conn.status == 404
    end
  end

  describe "POST /api/v1/agents/:agent_slug/chat" do
    test "returns 403 when api_key lacks agents scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/agents/my-agent/chat", %{
          "messages" => [%{"role" => "user", "content" => "hello"}]
        })

      assert conn.status == 403
      assert conn.halted
    end

    test "returns 400 when messages array is empty", %{conn: conn} do
      {raw_key, _} = create_api_key([:agents])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/agents/my-agent/chat", %{"messages" => []})

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["message"] =~ "messages"
    end

    test "returns 404 when agent does not exist", %{conn: conn} do
      {raw_key, _} = create_api_key([:agents])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/agents/nonexistent-agent/chat", %{
          "messages" => [%{"role" => "user", "content" => "hello"}]
        })

      assert conn.status == 404
    end
  end

  # ── OCR additional tests ─────────────────────────────────────────────────

  describe "POST /api/v1/ocr - additional" do
    test "returns 400 when model is missing but has ocr scope", %{conn: conn} do
      {raw_key, _} = create_api_key([:ocr])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/ocr", %{})

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["message"] =~ "model" or body["error"]["message"] =~ "OCR"
    end

    test "proxies OCR requests to Backplane", %{conn: conn} do
      {raw_key, _} = create_api_key([:ocr])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/ocr", %{"model" => "nonexistent-vision-model"})

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["content"] == "Backplane chat response"
    end
  end

  # ── Authentication tests ─────────────────────────────────────────────────

  describe "API authentication" do
    test "returns 401 when no auth header is provided", %{conn: conn} do
      conn = get(conn, "/api/v1/models")

      assert conn.status == 401
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["type"] == "authentication_error"
    end

    test "returns 401 for invalid API key", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer gsk_invalid_key_that_does_not_exist_1234")
        |> get("/api/v1/models")

      assert conn.status == 401
    end

    test "x-api-key header works for authentication", %{conn: conn} do
      {raw_key, _} = create_api_key([:models_list])

      conn =
        conn
        |> put_req_header("x-api-key", raw_key)
        |> get("/api/v1/models")

      assert conn.status == 200
    end
  end

  # ── Tool passthrough ─────────────────────────────────────────────────

  describe "tool passthrough" do
    test "chat/completions accepts tools array without crashing", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      tools = [
        %{
          "type" => "function",
          "function" => %{
            "name" => "get_weather",
            "description" => "Get weather for a location",
            "parameters" => %{
              "type" => "object",
              "properties" => %{
                "location" => %{"type" => "string"}
              },
              "required" => ["location"]
            }
          }
        }
      ]

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "gpt-4o",
          "messages" => [%{"role" => "user", "content" => "What's the weather?"}],
          "tools" => tools,
          "tool_choice" => "auto"
        })

      # Should not crash — may fail on provider, not on tool parsing
      refute conn.status == 500
    end

    test "messages accepts tools array without crashing", %{conn: conn} do
      {raw_key, _} = create_api_key([:messages])

      tools = [
        %{
          "name" => "get_weather",
          "description" => "Get weather for a location",
          "input_schema" => %{
            "type" => "object",
            "properties" => %{
              "location" => %{"type" => "string"}
            },
            "required" => ["location"]
          }
        }
      ]

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => "claude-sonnet-4-20250514",
          "messages" => [%{"role" => "user", "content" => "What's the weather?"}],
          "tools" => tools
        })

      # Should not crash — may fail on provider, not on tool parsing
      refute conn.status == 500
    end
  end

  # ── Format-aware error responses ──────────────────────────────────────

  describe "format-aware error responses" do
    test "401 on /messages returns Anthropic error format", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer gsk_invalid_key_that_does_not_exist_1234")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{})

      assert conn.status == 401
      body = Jason.decode!(conn.resp_body)
      assert body["type"] == "error"
      assert body["error"]["type"] == "authentication_error"
    end

    test "401 on /chat/completions returns OpenAI error format", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer gsk_invalid_key_that_does_not_exist_1234")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{})

      assert conn.status == 401
      body = Jason.decode!(conn.resp_body)
      refute Map.has_key?(body, "type")
      assert body["error"]["type"] == "authentication_error"
    end
  end

  # ── Scope isolation ──────────────────────────────────────────────────

  describe "scope isolation" do
    test "messages-only key can access /messages but not /chat/completions", %{conn: conn} do
      {raw_key, _} = create_api_key([:messages])

      # Messages endpoint should work (may fail on provider, not scope)
      messages_conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => "claude-sonnet-4-20250514",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      # Should not be 403 (scope error)
      refute messages_conn.status == 403

      # Chat completions should be rejected
      chat_conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "gpt-4o",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert chat_conn.status == 403
    end
  end

  # ── Nil content safety ─────────────────────────────────────────────────

  describe "nil content safety" do
    test "chat/completions does not crash when message content is nil", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "gpt-4o",
          "messages" => [%{"role" => "user"}]
        })

      # Should not crash — may fail on provider resolution, not on nil content
      refute conn.status == 500
    end

    test "chat/completions does not crash when system message content is nil", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "gpt-4o",
          "messages" => [
            %{"role" => "system"},
            %{"role" => "user", "content" => "hi"}
          ]
        })

      # Should not crash with ArgumentError on nil string concatenation
      refute conn.status == 500
    end

    test "agent chat does not crash when message content is nil", %{conn: conn} do
      {raw_key, _} = create_api_key([:agents])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/agents/some-agent/chat", %{
          "messages" => [%{"role" => "user"}]
        })

      # Should return 404 (agent not found), not 500 (crash)
      assert conn.status == 404
    end
  end

  # ── Input Validation Security Tests ────────────────────────────────────────

  describe "model length validation" do
    test "rejects oversized model string in chat completions", %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])
      long_model = String.duplicate("a", 300)

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => long_model,
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["message"] =~ "256"
    end

    test "rejects oversized model string in messages", %{conn: conn} do
      {raw_key, _} = create_api_key([:messages])
      long_model = String.duplicate("a", 300)

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => long_model,
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["message"] =~ "256"
    end
  end

  describe "OCR image URL validation" do
    test "rejects private network URLs in OCR endpoint", %{conn: conn} do
      {raw_key, _} = create_api_key([:ocr])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/ocr", %{
          "model" => "gpt-4o",
          "image" => "http://169.254.169.254/latest/meta-data/"
        })

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["message"] =~ "private"
    end

    test "rejects non-http scheme in OCR image URL", %{conn: conn} do
      {raw_key, _} = create_api_key([:ocr])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/ocr", %{
          "model" => "gpt-4o",
          "image" => "file:///etc/passwd"
        })

      assert conn.status == 400
      body = Jason.decode!(conn.resp_body)
      assert body["error"]["message"] =~ "http"
    end
  end

  defp send_chat(conn, key, endpoint, params) do
    base = %{"model" => "test", "messages" => [%{"role" => "user", "content" => "hello"}]}

    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/" <> endpoint, Map.merge(base, params))
  end

  describe "POST /api/v1/responses" do
    test "authenticates before forwarding and applies chat scope and model restrictions", %{
      conn: conn
    } do
      {other, _} = create_api_key([:messages])
      {limited, _} = create_api_key_with_allowed_models([:chat_completions], ["other"])

      assert conn |> post("/api/v1/responses", %{}) |> json_response(401)

      for key <- [other, limited], stream <- [false, true] do
        response = send_responses(conn, key, %{"stream" => stream})
        assert response.halted
        assert %{"error" => %{"type" => "permission_error"}} = json_response(response, 403)
      end
    end

    test "does not forward operations on shared upstream objects", %{conn: conn, stub: stub} do
      {raw, key} = create_api_key([:chat_completions])
      Req.Test.stub(stub, fn _conn -> flunk("unexpected upstream request") end)

      for opts <- [
            %{"model" => ""},
            %{"input" => []},
            %{"store" => true},
            %{"background" => true},
            %{"conversation" => "conv_hidden"},
            %{"previous_response_id" => "resp_hidden"},
            %{"input" => [%{"type" => "item_reference", "id" => "item_hidden"}]},
            %{
              "input" => [
                %{"role" => "user", "content" => [%{"type" => "input_image", "file_id" => "f"}]}
              ]
            },
            %{"tools" => [%{"type" => "file_search", "vector_store_ids" => ["vs_hidden"]}]},
            %{"tools" => [%{"type" => "mcp"}]}
          ] do
        response = send_responses(conn, raw, opts)
        assert %{"error" => %{"type" => "invalid_request_error"}} = json_response(response, 400)
      end

      assert {:ok, []} = ApiUsageLog.for_api_key(key.id)
    end

    test "forwards the Flutter input, inline image and function history with storage disabled", %{
      conn: conn,
      stub: stub
    } do
      {raw, key} = create_api_key([:chat_completions])

      params = %{
        "input" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "hello"},
              %{"type" => "input_image", "image_url" => "data:image/png;base64,YQ=="}
            ]
          },
          %{
            "type" => "function_call",
            "call_id" => "c1",
            "name" => "lookup",
            "arguments" => "{}"
          },
          %{"type" => "function_call_output", "call_id" => "c1", "output" => "ok"}
        ],
        "instructions" => "Be brief.",
        "max_output_tokens" => 2048,
        "tools" => [
          %{"type" => "function", "name" => "lookup", "parameters" => %{"type" => "object"}}
        ]
      }

      body = %{
        "id" => "resp_ok",
        "status" => "completed",
        "output" => [
          %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "hi"}]}
        ],
        "usage" => %{"input_tokens" => 2, "output_tokens" => 5, "total_tokens" => 7}
      }

      Req.Test.stub(stub, fn upstream ->
        assert upstream.request_path == "/v1/responses"
        {:ok, json, upstream} = Plug.Conn.read_body(upstream)
        expected = Map.merge(params, %{"model" => "test", "store" => false, "stream" => false})
        assert Jason.decode!(json) == expected
        Req.Test.json(upstream, body)
      end)

      assert conn |> send_responses(raw, params) |> json_response(200) == body
      assert {:ok, [%{status: :success, total_tokens: 7}]} = ApiUsageLog.for_api_key(key.id)
    end

    test "relays native SSE frames and records nested completion usage", %{conn: conn, stub: stub} do
      {raw, key} = create_api_key([:chat_completions])

      frames = """
      event: response.output_text.delta
      data: {"type":"response.output_text.delta","delta":"hello"}

      event: response.completed
      data: {"type":"response.completed","response":{"usage":{"input_tokens":3,"output_tokens":5}}}

      """

      Req.Test.stub(stub, fn upstream ->
        assert upstream.request_path == "/v1/responses"
        assert get_req_header(upstream, "accept") == ["text/event-stream, application/json"]
        {:ok, json, upstream} = Plug.Conn.read_body(upstream)
        assert %{"input" => "hi", "stream" => true, "store" => false} = Jason.decode!(json)
        Req.Test.text(upstream, frames)
      end)

      response = send_responses(conn, raw, %{"stream" => true})
      assert response.status == 200
      assert response.resp_body == frames

      assert {:ok, [%{status: :success, prompt_tokens: 3, completion_tokens: 5, total_tokens: 8}]} =
               ApiUsageLog.for_api_key(key.id)
    end

    test "upstream rejection before first frame preserves status and JSON", %{
      conn: conn,
      stub: stub
    } do
      {raw, key} = create_api_key([:chat_completions])

      Req.Test.stub(stub, fn upstream ->
        upstream |> put_status(429) |> Req.Test.json(%{"error" => %{"message" => "retry later"}})
      end)

      response = send_responses(conn, raw, %{"stream" => true})
      assert json_response(response, 429)["error"]["message"] == "retry later"
      assert {:ok, [%{status: :rate_limited}]} = ApiUsageLog.for_api_key(key.id)
    end

    test "truncation or failure produces a typed error event, never a completion", %{
      conn: conn,
      stub: stub
    } do
      for suffix <- [
            "",
            "data: [DONE]\n\n",
            ~s(data: {"type":"response.incomplete"}\n\n),
            ~s(data: {"type":"response.failed","response":{"error":{"message":"failed"}}}\n\n)
          ] do
        {raw, key} = create_api_key([:chat_completions])

        Req.Test.stub(stub, fn upstream ->
          Req.Test.text(
            upstream,
            ~s(data: {"type":"response.output_text.delta","delta":"hi"}\n\n) <> suffix
          )
        end)

        response = send_responses(conn, raw, %{"stream" => true})
        assert response.status == 200
        assert response.resp_body =~ "event: error"
        assert response.resp_body =~ ~s("type":"error")
        refute response.resp_body =~ "response.completed"
        assert {:ok, [%{status: :error}]} = ApiUsageLog.for_api_key(key.id)
      end
    end
  end

  defp send_responses(conn, key, params) do
    accept = if params["stream"], do: "text/event-stream", else: "application/json"

    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", accept)
    |> post("/api/v1/responses", Map.merge(%{"model" => "test", "input" => "hi"}, params))
  end

  describe "native Backplane payloads" do
    test "preserves images, tool blocks and the provider stop reason", %{conn: conn, stub: stub} do
      {raw, _key} = create_api_key([:messages])

      tool = %{
        "type" => "tool_use",
        "id" => "id1",
        "name" => "lookup",
        "input" => %{"city" => "NY"}
      }

      image = %{
        "type" => "image",
        "source" => %{"type" => "url", "url" => "https://example.com/a.jpg"}
      }

      result = %{"type" => "tool_result", "tool_use_id" => "id1", "content" => "OK"}

      params = %{
        "system" => [%{"type" => "text", "text" => "test"}],
        "tool_choice" => %{"type" => "auto"},
        "messages" => [
          %{"role" => "user", "content" => [image]},
          %{"role" => "assistant", "content" => [tool]},
          %{"role" => "user", "content" => [result]}
        ]
      }

      response = %{
        "id" => "msg_native",
        "type" => "message",
        "stop_reason" => "tool_use",
        "content" => [%{"type" => "text", "text" => "ok"}, tool]
      }

      Req.Test.stub(stub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Map.take(Jason.decode!(body), Map.keys(params)) == params
        Req.Test.json(conn, response)
      end)

      assert conn |> send_chat(raw, "messages", params) |> json_response(200) == response
    end

    test "keeps OpenAI tools, null content and all choices", %{conn: conn, stub: stub} do
      {raw, _key} = create_api_key([:chat_completions])

      assistant = %{
        "role" => "assistant",
        "content" => nil,
        "tool_calls" => [
          %{"id" => "c1", "function" => %{"name" => "lookup", "arguments" => "{}"}}
        ]
      }

      messages = [assistant, %{"role" => "tool", "tool_call_id" => "c1", "content" => "ok"}]

      response = %{
        "id" => "upstream-id",
        "choices" => [
          %{"message" => assistant, "finish_reason" => "tool_calls"},
          %{"finish_reason" => "length"}
        ]
      }

      Req.Test.stub(stub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["messages"] == messages
        Req.Test.json(conn, response)
      end)

      assert conn
             |> send_chat(raw, "chat/completions", %{"messages" => messages})
             |> json_response(200) == response
    end

    test "a stored agent supplies its model and system prompt", %{conn: conn, stub: stub} do
      {raw, _key} = create_api_key([:agents])

      {:ok, agent} =
        GsmlgAppAdmin.AI.Agent.create(%{
          slug: "stored-agent",
          name: "Test agent",
          model: "stored-model",
          system_prompt: "stored prompt"
        })

      Req.Test.stub(stub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert %{
                 "model" => "stored-model",
                 "messages" => [%{"role" => "system", "content" => "stored prompt"} | _]
               } = Jason.decode!(body)

        Req.Test.json(conn, %{"choices" => [%{"message" => %{"content" => "agent success"}}]})
      end)

      response = send_chat(conn, raw, "agents/#{agent.slug}/chat", %{"model" => nil})
      assert %{"content" => "agent success", "iterations" => 1} = json_response(response, 200)
    end

    test "agent options that cannot be honored are rejected", %{conn: conn} do
      {raw, _key} = create_api_key([:agents])

      for options <- [%{"stream" => true}, %{"max_iterations" => 2}] do
        response = send_chat(conn, raw, "agents/stored-agent/chat", options)
        assert %{"error" => %{"type" => "invalid_request_error"}} = json_response(response, 400)
      end
    end
  end

  describe "streaming responses" do
    for {endpoint, scope, terminal} <- [
          {"chat/completions", :chat_completions, "[DONE]"},
          {"messages", :messages, "message_stop"}
        ] do
      test "#{endpoint} preserves an HTTP 429 before the first frame", %{conn: conn, stub: stub} do
        {raw, key} = create_api_key([unquote(scope)])

        Req.Test.stub(stub, fn conn ->
          conn
          |> put_status(429)
          |> Req.Test.json(%{"type" => "error", "error" => %{"message" => "retry later"}})
        end)

        response = send_chat(conn, raw, unquote(endpoint), %{"stream" => true})
        assert json_response(response, 429)["error"]["message"] == "retry later"
        assert {:ok, [%{status: :rate_limited}]} = ApiUsageLog.for_api_key(key.id)
      end

      test "#{endpoint} reports truncated and failed streams without success markers", %{
        conn: conn,
        stub: stub
      } do
        for suffix <- ["", ~s(event: error\ndata: {"type":"error","error":{"message":"bad"}}\n\n)] do
          {raw, key} = create_api_key([unquote(scope)])

          Req.Test.stub(stub, fn conn ->
            Req.Test.text(conn, ~s(data: {"id":"partial"}\n\n) <> suffix)
          end)

          response = send_chat(conn, raw, unquote(endpoint), %{"stream" => true})
          assert response.status == 200
          assert response.resp_body =~ "partial"
          assert response.resp_body =~ "error"
          refute response.resp_body =~ unquote(terminal)
          assert {:ok, [%{status: :error}]} = ApiUsageLog.for_api_key(key.id)
        end
      end
    end

    test "a disconnected client stops the upstream task without waiting for its frame timeout", %{
      conn: conn,
      stub: stub
    } do
      {_raw, key} = create_api_key([:chat_completions])
      observer = self()

      Req.Test.stub(stub, fn upstream ->
        send(observer, {:upstream, self()})
        Plug.Conn.send_resp(upstream, 200, "data: {}\n\ndata: [DONE]\n\n")
      end)

      request = %{
        "model" => "test",
        "messages" => [%{"role" => "user", "content" => "hello"}],
        "stream" => true
      }

      conn = %{conn | adapter: {DisconnectedClient, nil}}
      response = conn |> assign(:api_key, key) |> ChatCompletionsController.create(request)
      assert response.state == :chunked
      assert_received {:upstream, worker}
      refute Process.alive?(worker)
      refute_received {:DOWN, _, :process, ^worker, _}
    end

    test "empty stream returns a gateway error before headers", %{conn: conn, stub: stub} do
      {raw, key} = create_api_key([:chat_completions])
      Req.Test.stub(stub, fn conn -> Req.Test.text(conn, "") end)
      response = send_chat(conn, raw, "chat/completions", %{"stream" => true})
      assert json_response(response, 502)["error"]["type"] == "api_error"
      assert {:ok, [%{status: :error, total_tokens: nil}]} = ApiUsageLog.for_api_key(key.id)
    end

    test "OpenAI tool arguments and final usage pass through unchanged", %{conn: conn, stub: stub} do
      {raw, key} = create_api_key([:chat_completions])

      frames = """
      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"arguments":"{}"}}]}}]}

      data: {"choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}

      data: [DONE]

      """

      Req.Test.stub(stub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["stream_options"] == %{"include_usage" => true}
        Req.Test.text(conn, frames)
      end)

      response =
        send_chat(conn, raw, "chat/completions", %{
          "stream" => true,
          "stream_options" => %{"include_usage" => true}
        })

      assert response.resp_body == frames

      assert {:ok, [%{status: :success, prompt_tokens: 3, completion_tokens: 2, total_tokens: 5}]} =
               ApiUsageLog.for_api_key(key.id)
    end

    test "Anthropic tool deltas and cumulative usage survive streaming", %{conn: conn, stub: stub} do
      {raw, key} = create_api_key([:messages])

      frames = """
      event: message_start
      data: {"type":"message_start","message":{"usage":{"input_tokens":7,"output_tokens":1}}}

      event: content_block_delta
      data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{}"}}

      event: message_delta
      data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":4}}

      event: message_stop
      data: {"type":"message_stop"}

      """

      Req.Test.stub(stub, fn conn -> Req.Test.text(conn, frames) end)
      response = send_chat(conn, raw, "messages", %{"stream" => true})
      assert response.resp_body == frames

      assert {:ok,
              [%{status: :success, prompt_tokens: 7, completion_tokens: 4, total_tokens: 11}]} =
               ApiUsageLog.for_api_key(key.id)
    end
  end

  describe "streaming pre-validation" do
    setup %{stub: stub} do
      Req.Test.stub(stub, fn conn ->
        case conn.request_path do
          "/v1/chat/completions" ->
            Req.Test.text(conn, "data: [DONE]\n\n")

          "/v1/messages" ->
            Req.Test.text(conn, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
        end
      end)

      :ok
    end

    test "chat completions streaming starts when local model restrictions pass",
         %{conn: conn} do
      {raw_key, _} = create_api_key([:chat_completions])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/chat/completions", %{
          "model" => "nonexistent-stream-model",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "stream" => true
        })

      assert conn.status == 200
      assert conn.resp_body =~ "data:"
    end

    test "messages streaming starts when local model restrictions pass",
         %{conn: conn} do
      {raw_key, _} = create_api_key([:messages])

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{raw_key}")
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/messages", %{
          "model" => "nonexistent-stream-model",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "stream" => true
        })

      assert conn.status == 200
      assert conn.resp_body =~ "event:"
    end
  end
end
