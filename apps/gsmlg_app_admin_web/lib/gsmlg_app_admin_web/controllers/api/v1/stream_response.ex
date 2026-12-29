defmodule GsmlgAppAdminWeb.Api.V1.StreamResponse do
  @moduledoc false
  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  alias GsmlgAppAdmin.AI.BackplaneError
  alias GsmlgAppAdmin.AI.Gateway
  alias GsmlgAppAdminWeb.Api.V1.RequestHelpers

  @timeout 120_000

  def relay(conn, key, request, scope) do
    parent = self()
    ip = RequestHelpers.client_ip(conn)

    task =
      Task.Supervisor.async_nolink(
        GsmlgAppAdmin.TaskSupervisor,
        fn ->
          monitor = Process.monitor(parent)
          forward = fn frame, _decoded -> forward_frame(parent, monitor, frame) end
          Gateway.chat(key, request, scope: scope, request_ip: ip, stream_callback: forward)
        end,
        shutdown: :brutal_kill
      )

    await_stream(conn, task)
  end

  # Keep only one frame in flight, including when the client reads slowly.
  defp forward_frame(parent, monitor, frame) do
    send(parent, {:frame, self(), monitor, frame})

    receive do
      {^monitor, :ok} -> :ok
      {:DOWN, ^monitor, :process, ^parent, _} -> exit(:normal)
    after
      @timeout -> exit(:normal)
    end
  end

  defp await_stream(conn, %Task{ref: ref, pid: pid} = task) do
    receive do
      {:frame, ^pid, ack, frame} ->
        write_frame(start_stream(conn), task, ack, frame)

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        finish(conn, result)

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        finish(conn, {:error, :upstream_exit})
    after
      @timeout ->
        cancel(task)
        finish(conn, {:error, :timeout})
    end
  end

  defp start_stream(%{state: :chunked} = conn), do: conn

  defp start_stream(conn) do
    conn
    |> put_resp_content_type("text/event-stream")
    |> put_resp_header("cache-control", "no-cache")
    |> send_chunked(200)
  end

  defp write_frame(conn, task, ack, frame) do
    case chunk(conn, frame) do
      {:ok, conn} ->
        send(task.pid, {ack, :ok})
        await_stream(conn, task)

      {:error, _} ->
        cancel(task)
        conn
    end
  end

  defp cancel(%Task{pid: pid, ref: ref}) do
    Task.Supervisor.terminate_child(GsmlgAppAdmin.TaskSupervisor, pid)
    Process.demonitor(ref, [:flush])

    # A reply may already have arrived while the request timed out.
    receive do
      {^ref, _result} -> :ok
    after
      0 -> :ok
    end
  end

  defp finish(conn, {:ok, :streaming_complete}), do: conn

  defp finish(conn, {:error, reason}) do
    format = RequestHelpers.api_format(conn)
    {status, body} = error_response(format, reason)

    if conn.state == :chunked do
      case chunk(conn, error_event(conn, format, body)) do
        {:ok, conn} -> conn
        {:error, _} -> conn
      end
    else
      conn |> put_status(status) |> json(body)
    end
  end

  defp error_event(%{path_info: ~w(api v1 responses)}, _format, body) do
    # Flutter dispatches Responses events by the JSON type, even on early EOF.
    "event: error\ndata: " <> Jason.encode!(Map.put(body, "type", "error")) <> "\n\n"
  end

  defp error_event(_conn, format, body) do
    prefix = if format == :anthropic, do: "event: error\n", else: ""
    prefix <> "data: " <> Jason.encode!(body) <> "\n\n"
  end

  defp error_response(format, %BackplaneError{body: %{} = body} = error)
       when is_map_key(body, "error") do
    {RequestHelpers.backplane_error_status(error),
     RequestHelpers.backplane_error_body(format, error)}
  end

  defp error_response(format, %BackplaneError{} = error) do
    {RequestHelpers.backplane_error_status(error), generic_error(format)}
  end

  defp error_response(format, :timeout), do: {504, generic_error(format)}
  defp error_response(format, _), do: {502, generic_error(format)}

  defp generic_error(format) do
    RequestHelpers.error_body(format, "api_error", "Backplane stream failed or ended early.")
  end
end
