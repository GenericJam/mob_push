defmodule MobPush.HTTPTest do
  # MOB-614: Req 0.7 deprecates naming a Finch pool with a bare `finch: pool`
  # and prints a warning on every request that does. These tests send real
  # APNs and FCM pushes through Req's Finch adapter and mob_push's own Finch
  # pools, against local servers, and fail on any warning.
  #
  # The adapter is installed via `Req.default_options/1` (global) and stderr
  # is captured globally, hence async: false.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias MobPush.{APNS, FCM}

  # Req's own Finch adapter, with the request sent to the local server that
  # stands in for the host it was addressed to. The ports live in a
  # persistent term because FCM's OAuth exchange runs in MobPush.TokenCache.
  defmodule LoopbackAdapter do
    @moduledoc false

    def run(%{url: url} = request) do
      port = Map.fetch!(:persistent_term.get(__MODULE__), url.host)
      Req.Finch.run(%{request | url: %{url | scheme: "http", host: "127.0.0.1", port: port}})
    end
  end

  setup do
    original_req = Req.default_options()
    original_apns = Application.get_env(:mob_push, :apns)
    original_fcm = Application.get_env(:mob_push, :fcm)

    on_exit(fn ->
      Req.default_options(original_req)
      :persistent_term.erase(LoopbackAdapter)
      restore_env(:apns, original_apns)
      restore_env(:fcm, original_fcm)
    end)

    :persistent_term.put(LoopbackAdapter, %{
      "api.sandbox.push.apple.com" => start_server(&serve_http2/1),
      "oauth2.googleapis.com" => start_server(&serve_http1/1),
      "fcm.googleapis.com" => start_server(&serve_http1/1)
    })

    Req.default_options(adapter: LoopbackAdapter)
    :ok
  end

  test "an APNs send over MobPush.APNSFinch (HTTP/2) prints no warning" do
    key_id = "HTTP#{System.unique_integer([:positive])}"
    on_exit(fn -> MobPush.TokenCache.evict({:apns_jwt, key_id}) end)

    Application.put_env(:mob_push, :apns,
      key_id: key_id,
      team_id: "TEAMID1234",
      bundle_id: "com.example.app",
      key_pem: ec_pem(),
      env: :sandbox
    )

    assert {:ok, stderr, log} =
             send_quietly(fn -> APNS.send("devicetoken", %{title: "a", body: "b"}) end)

    assert stderr == ""
    assert log == ""
  end

  test "an FCM OAuth exchange and send over MobPush.Finch (HTTP/1.1) print no warning" do
    email = "http#{System.unique_integer([:positive])}@example.iam.gserviceaccount.com"
    on_exit(fn -> MobPush.TokenCache.evict({:fcm_token, email}) end)

    Application.put_env(:mob_push, :fcm,
      project_id: "proj",
      service_account_json: %{"client_email" => email, "private_key" => rsa_pem()}
    )

    assert {:ok, stderr, log} =
             send_quietly(fn -> FCM.send("fcmtoken", %{title: "a", body: "b"}) end)

    assert stderr == ""
    assert log == ""
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp send_quietly(fun) do
    {{result, stderr}, log} = with_log(fn -> with_io(:stderr, fun) end)
    {result, stderr, log}
  end

  # The acceptor owns the listener, so the server outlives the test process
  # until teardown. Teardown stops the Finch pools for the server first: a
  # live HTTP/2 pool would otherwise reconnect to the closed port and keep
  # logging "Failed to connect" after the test. Killing the acceptor then
  # closes the listener and kills its linked handlers.
  defp start_server(serve) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])

    {:ok, port} = :inet.port(listen)
    acceptor = spawn(fn -> receive(do: (:go -> accept_loop(listen, serve))) end)
    :ok = :gen_tcp.controlling_process(listen, acceptor)
    send(acceptor, :go)

    on_exit(fn ->
      for finch <- [MobPush.APNSFinch, MobPush.Finch],
          do: Finch.stop_pool(finch, "http://127.0.0.1:#{port}")

      Process.exit(acceptor, :kill)
    end)

    port
  end

  defp accept_loop(listen, serve) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        pid = spawn_link(fn -> receive(do: (:go -> serve.(socket))) end)
        :ok = :gen_tcp.controlling_process(socket, pid)
        send(pid, :go)
        accept_loop(listen, serve)

      {:error, _closed} ->
        :ok
    end
  end

  # One HTTP/1.1 request per connection, answered with a 200 whose JSON body
  # also serves as an OAuth token response.
  defp serve_http1(socket) do
    with {:ok, head, body} <- recv_head(socket, ""),
         :ok <- recv_body(socket, content_length(head) - byte_size(body)) do
      json = ~s({"access_token":"ya29.test","expires_in":3600})

      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
          "content-length: #{byte_size(json)}\r\nconnection: close\r\n\r\n" <> json
      )
    end

    :gen_tcp.close(socket)
  end

  defp recv_head(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, body] ->
        {:ok, head, body}

      [_incomplete] ->
        with {:ok, data} <- :gen_tcp.recv(socket, 0, 5_000),
             do: recv_head(socket, buffer <> data)
    end
  end

  defp content_length(head) do
    case Regex.run(~r/^content-length:\s*(\d+)/im, head) do
      [_, length] -> String.to_integer(length)
      nil -> 0
    end
  end

  defp recv_body(_socket, remaining) when remaining <= 0, do: :ok

  defp recv_body(socket, remaining) do
    with {:ok, _data} <- :gen_tcp.recv(socket, remaining, 5_000), do: :ok
  end

  # Minimal h2c (prior knowledge) server: exchanges SETTINGS and answers each
  # request stream with `:status: 200` once the client ends it.
  @end_stream 0x1
  defp serve_http2(socket) do
    with {:ok, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"} <- :gen_tcp.recv(socket, 24, 5_000),
         :ok <- :gen_tcp.send(socket, frame(0x4, 0, 0, "")) do
      http2_loop(socket)
    end

    :gen_tcp.close(socket)
  end

  defp http2_loop(socket) do
    with {:ok, <<length::24, type, flags, _::1, stream::31>>} <- :gen_tcp.recv(socket, 9, 5_000),
         {:ok, _payload} <- recv_payload(socket, length) do
      cond do
        # Client SETTINGS: acknowledge.
        type == 0x4 and Bitwise.band(flags, 0x1) == 0 ->
          :gen_tcp.send(socket, frame(0x4, 0x1, 0, ""))

        # HEADERS or DATA ending a request: HEADERS `:status: 200` (HPACK
        # static index 8), END_HEADERS | END_STREAM.
        type in [0x0, 0x1] and Bitwise.band(flags, @end_stream) != 0 ->
          :gen_tcp.send(socket, frame(0x1, 0x4 + @end_stream, stream, <<0x88>>))

        true ->
          :ok
      end

      http2_loop(socket)
    end
  end

  defp recv_payload(_socket, 0), do: {:ok, ""}
  defp recv_payload(socket, length), do: :gen_tcp.recv(socket, length, 5_000)

  defp frame(type, flags, stream, payload),
    do: <<byte_size(payload)::24, type, flags, 0::1, stream::31, payload::binary>>

  defp restore_env(key, nil), do: Application.delete_env(:mob_push, key)
  defp restore_env(key, value), do: Application.put_env(:mob_push, key, value)

  defp ec_pem do
    {_, pem} = JOSE.JWK.to_pem(JOSE.JWK.generate_key({:ec, "P-256"}))
    pem
  end

  defp rsa_pem do
    {_, pem} = JOSE.JWK.to_pem(JOSE.JWK.generate_key({:rsa, 2048}))
    pem
  end
end
