defmodule GsmlgAppAdminWeb.Api.V1.MobileLookupTest do
  use GsmlgAppAdminWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias GsmlgAppAdmin.Mobile
  alias GsmlgAppAdminWeb.Mobile.IpLocation

  @dns "/api/v1/lookup/dns"
  @ip "/api/v1/lookup/ip"

  setup do
    original = Application.get_env(:gsmlg_app_admin_web, :mobile_lookup, [])
    set_resolver([])
    on_exit(fn -> set_resolver(original) end)
    {:ok, device} = Mobile.register("lookup@example.org", "test-only-credentials", "Phone")
    {:ok, token: device.access_token}
  end

  test "lookups require a device session and are absent until configured", %{token: token} do
    for service <- ~w(dns ip_location), do: refute(service in capabilities(token))

    for path <- [@dns, @ip] do
      assert post(build_conn(), path, %{}) |> json_response(401)
      assert post(auth("gsk_no_device"), path, %{}) |> json_response(401)

      assert %{"error" => %{"type" => "lookup_disabled"}} =
               post(auth(token), path, %{}) |> json_response(403)
    end

    for config <- [[resolver: "dns.example.org"], [resolver: "127.0.0.1", port: "65536"]] do
      set_resolver(config)
      refute "dns" in capabilities(token)
    end
  end

  test "DNS accepts only supported types and dotted ASCII names in bodies", %{token: token} do
    set_resolver(resolver: "127.0.0.1")
    assert "dns" in capabilities(token)
    body = %{"query" => "example.org", "type" => "A"}

    for invalid <- [
          %{},
          Map.put(body, "resolver", "127.0.0.2"),
          %{body | "type" => "ANY"},
          %{body | "type" => 1},
          %{body | "query" => "localhost"},
          %{body | "query" => "private.local"},
          %{body | "query" => "site..org"},
          %{body | "query" => "127.0.0.1"},
          %{body | "query" => "https://example.org"},
          %{body | "query" => "example.org\n"},
          %{body | "query" => String.duplicate("a", 64) <> ".org"}
        ] do
      assert post(auth(token), @dns, invalid) |> json_response(422)
    end

    assert post(auth(token), @dns <> "?query=example.org", body) |> json_response(422)
  end

  test "a loopback resolver handles all six DNS types, empty answers and NXDOMAIN", %{
    token: token
  } do
    for {type, values, expected} <- [
          {"A", [{192, 0, 2, 7}], ["192.0.2.7"]},
          {"AAAA", [{0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}], ["2001:db8::1"]},
          {"NS", [~c"ns.example.org"], ["ns.example.org"]},
          {"CNAME", [~c"real.example.org"], ["real.example.org"]},
          {"MX", [{5, ~c"mail.example.org"}], ["5 mail.example.org"]},
          {"TXT", [[~c"abc", ~c"def\n"]], ["abcdef "]},
          {"TXT", [], []},
          {"A", :nxdomain, []}
        ] do
      conn = resolve(token, type, values)
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert get_resp_header(conn, "x-ratelimit-remaining") != []
      assert json_response(conn, 200) == %{"type" => type, "data" => expected}
    end
  end

  test "resolver errors return a generic error without exposing the upstream", %{token: token} do
    assert %{"error" => %{"type" => "lookup_failed", "message" => "Lookup failed."}} =
             resolve(token, "A", :refused) |> json_response(502)
  end

  test "both services share the existing gateway quota across devices", %{token: token} do
    {:ok, %{api_key: key}} = Mobile.authenticate(token)
    {:ok, other} = Mobile.login("lookup@example.org", "test-only-credentials", "Tablet")
    now = System.system_time(:second)

    for _ <- 1..key.rate_limit_rpm do
      :ets.insert(:api_gateway_rate_limits, {key.id, :minute, now})
    end

    assert post(auth(token), @dns, %{}) |> json_response(429)
    assert post(auth(other.access_token), @ip, %{}) |> json_response(429)
  end

  @tag :tmp_dir
  test "a bad MMDB does not prevent startup or advertise a service", %{token: token, tmp_dir: dir} do
    file = Path.join(dir, "corrupt.mmdb")
    File.write!(file, <<0xAB, 0xCD, 0xEF, "MaxMind.com", 0xFF>>)
    assert capture_log(fn -> assert IpLocation.init(file) == :disabled end) =~ "disabled"
    refute "ip_location" in capabilities(token)
    assert post(auth(token), @ip, %{"query" => "192.0.2.1"}) |> json_response(403)
  end

  @tag :tmp_dir
  test "the local MMDB returns only public location fields and rejects non-IP inputs", %{
    token: token,
    tmp_dir: dir
  } do
    file = Path.join(dir, "example.mmdb")
    File.write!(file, fixture())
    assert :ok = IpLocation.init(file)
    File.rm!(file)
    assert "ip_location" in capabilities(token)

    conn = post(auth(token), @ip, %{"query" => "192.0.2.7"})
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert %{"data" => data} = json_response(conn, 200)
    assert data["country"] == %{"iso_code" => "XX", "names" => %{"en" => "Example"}}
    assert data["location"] == %{"latitude" => 30, "longitude" => 60}
    refute conn.resp_body =~ "private"

    for missing <- ["8.8.8.8", "2001:db8::1"] do
      assert %{"data" => nil} =
               post(auth(token), @ip, %{"query" => missing}) |> json_response(200)
    end

    for invalid <- [
          "192.0.2.7:80",
          "127.1",
          "fe80::1%en0",
          "example.org",
          "file:///tmp/example.mmdb",
          7
        ] do
      assert post(auth(token), @ip, %{"query" => invalid}) |> json_response(422)
    end
  end

  defp set_resolver(config), do: Application.put_env(:gsmlg_app_admin_web, :mobile_lookup, config)
  defp auth(token), do: put_req_header(build_conn(), "authorization", "Bearer " <> token)

  defp capabilities(token) do
    get(auth(token), "/api/v1/capabilities") |> json_response(200) |> Map.fetch!("services")
  end

  defp resolve(token, type, values) do
    {:ok, socket} = :gen_udp.open(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    set_resolver(resolver: "127.0.0.1", port: Integer.to_string(port))
    server = Task.async(fn -> reply(socket, values) end)
    conn = post(auth(token), @dns, %{"query" => "ExAmple.org.", "type" => type})
    assert :ok = Task.await(server)
    :gen_udp.close(socket)
    conn
  end

  defp reply(socket, values) do
    {:ok, {ip, port, packet}} = :gen_udp.recv(socket, 0, 4_000)
    {:ok, query} = :inet_dns.decode(packet)
    [question] = :inet_dns.msg(query, :qdlist)
    assert :inet_dns.dns_query(question, :domain) == ~c"example.org"
    type = :inet_dns.dns_query(question, :type)
    code = Map.get(%{nxdomain: 3, refused: 5}, values, 0)
    header = :inet_dns.make_header(:inet_dns.msg(query, :header), qr: true, ra: true, rcode: code)

    records =
      for value <- if(is_list(values), do: values, else: []) do
        :inet_dns.make_rr(domain: ~c"example.org", class: :in, ttl: 60, type: type, data: value)
      end

    response = :inet_dns.make_msg(header: header, qdlist: [question], anlist: records)
    :gen_udp.send(socket, ip, port, :inet_dns.encode(response))
  end

  # A one-node IPv4 test tree. High addresses point to a single synthetic record.
  defp fixture do
    meta = %{
      "binary_format_major_version" => 2,
      "database_type" => "Test-City",
      "ip_version" => 4,
      "node_count" => 1,
      "record_size" => 24
    }

    record = %{
      "country" => %{"names" => %{"en" => "Example", "private" => "private"}, "iso_code" => "XX"},
      "location" => %{"latitude" => 30, "longitude" => 60, "private" => "private"},
      "private" => "private"
    }

    <<1::24, 17::24, 0::128>> <>
      encode(record) <> <<0xAB, 0xCD, 0xEF>> <> "MaxMind.com" <> encode(meta)
  end

  defp encode(map) when is_map(map) do
    entries = for {key, value} <- map, into: "", do: encode(key) <> encode(value)
    <<7::3, map_size(map)::5>> <> entries
  end

  defp encode(value) when is_integer(value), do: <<5::3, 1::5, value>>
  defp encode(value) when is_binary(value), do: <<2::3, byte_size(value)::5, value::binary>>
end
