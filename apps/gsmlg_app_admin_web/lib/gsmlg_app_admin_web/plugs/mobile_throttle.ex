defmodule GsmlgAppAdminWeb.Plugs.MobileThrottle do
  @moduledoc """
  Bound password work and refresh attempts before database access. This local
  guard uses the actual peer address. Configure a separate edge rate limit
  when the API is served behind a proxy or on multiple nodes.
  """
  @behaviour Plug

  import Plug.Conn

  @table :mobile_auth_limits

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    now = System.system_time(:second)
    window = div(now, 60)
    bucket = {conn.remote_ip, window}
    attempts = :ets.update_counter(@table, bucket, {2, 1}, {bucket, 0})

    if attempts == 1 do
      :ets.select_delete(@table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", window}], [true]}])
    end

    if attempts > 30 do
      conn
      |> put_resp_header("retry-after", Integer.to_string(60 - rem(now, 60)))
      |> put_status(429)
      |> Phoenix.Controller.json(%{
        error: %{type: "rate_limit_error", message: "Try again later."}
      })
      |> halt()
    else
      conn
    end
  end
end
