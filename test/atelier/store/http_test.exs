defmodule Atelier.Store.HTTPTest do
  @moduledoc """
  The HTTP store's own decisions — the ones the far side cannot make for it:
  where it will send a key, what it repeats, what it keeps, and how a status
  code becomes an answer. The conformance suite in `atelier_web` holds it to the
  database's answers over a real socket; this is everything around that.
  """

  use ExUnit.Case, async: false

  alias Atelier.Store.HTTP
  alias Atelier.Store.HTTP.Cache

  setup do
    previous = Application.get_env(:atelier_runner, :store)

    on_exit(fn -> Application.put_env(:atelier_runner, :store, previous) end)

    configure("http://localhost:4000/api/runner")

    {:ok, _} =
      start_supervised(%{id: Cache, start: {GenServer, :start_link, [Cache, [], [name: Cache]]}})

    :ok
  end

  defp configure(url, extra \\ []) do
    Application.put_env(
      :atelier_runner,
      :store,
      {HTTP,
       [
         base_url: url,
         key: "test-key",
         retries: 2,
         req_options: [plug: {Req.Test, __MODULE__}, retry_delay: 0]
       ] ++ extra}
    )
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  describe "where it will send a key" do
    test "not over plain HTTP to a public host" do
      configure("http://runner.example.com/api")
      assert_raise ArgumentError, ~r/plain HTTP/, &HTTP.check!/0
    end

    test "over plain HTTP to Fly's private network, or when told to" do
      Req.Test.stub(__MODULE__, &json(&1, 200, %{"wire_format" => 1}))

      configure("http://myapp.internal:4000/api")
      assert HTTP.check!() == :ok

      configure("http://myapp.flycast/api")
      assert HTTP.check!() == :ok

      configure("http://runner.example.com/api", allow_insecure: true)
      assert HTTP.check!() == :ok
    end

    test "not to a far side that speaks another wire format" do
      Req.Test.stub(__MODULE__, &json(&1, 200, %{"wire_format" => 99}))
      assert_raise ArgumentError, ~r/wire format 99/, &HTTP.check!/0
    end

    test "a far side not up yet is waited for, not crashed on" do
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :econnrefused))

      ExUnit.CaptureLog.capture_log(fn -> assert HTTP.check!() == :ok end)
    end

    test "the key goes as a bearer token" do
      test = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test, {:auth, Plug.Conn.get_req_header(conn, "authorization")})
        json(conn, 200, %{"seq" => 4})
      end)

      assert {:ok, 4} = HTTP.next_trace_seq(Ecto.UUID.generate())
      assert_receive {:auth, ["Bearer test-key"]}
    end
  end

  describe "what it repeats" do
    test "a read, after a failure" do
      counter = :counters.new(1, [])

      Req.Test.stub(__MODULE__, fn conn ->
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) < 3,
          do: Plug.Conn.send_resp(conn, 503, ""),
          else: json(conn, 200, %{"seq" => 1})
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, 1} = HTTP.next_trace_seq(Ecto.UUID.generate())
      end)

      assert :counters.get(counter, 1) == 3
    end

    test "never an update to a run, which might have landed" do
      counter = :counters.new(1, [])

      Req.Test.stub(__MODULE__, fn conn ->
        :counters.add(counter, 1, 1)
        Plug.Conn.send_resp(conn, 503, "")
      end)

      run = %Atelier.Schema.Run{id: Ecto.UUID.generate(), lock_version: 3}

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unavailable} = HTTP.update_run(run, %{status: "completed"})
      end)

      assert :counters.get(counter, 1) == 1
    end

    test "a claim, because it names itself" do
      test = self()
      counter = :counters.new(1, [])

      Req.Test.stub(__MODULE__, fn conn ->
        :counters.add(counter, 1, 1)
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:claim, Jason.decode!(body)["id"]})

        if :counters.get(counter, 1) == 1,
          do: Plug.Conn.send_resp(conn, 503, ""),
          else: json(conn, 201, %{"run" => %{"id" => Ecto.UUID.generate(), "node_id" => "a"}})
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{node_id: "a"}} =
                 HTTP.claim_node(%Atelier.Schema.Run{id: Ecto.UUID.generate()}, %{node_id: "a"})
      end)

      assert_receive {:claim, first}
      assert_receive {:claim, ^first}
    end
  end

  describe "what a status code means" do
    test "404, 409 and 412 are the store's own answers" do
      run = %Atelier.Schema.Run{id: Ecto.UUID.generate(), lock_version: 1}

      Req.Test.stub(__MODULE__, &json(&1, 404, %{"error" => %{"code" => "not_found"}}))
      assert {:error, :not_found} = HTTP.get_run(run.id)

      Req.Test.stub(__MODULE__, &json(&1, 409, %{"error" => %{"code" => "taken"}}))
      assert :taken = HTTP.claim_node(run, %{node_id: "a"})

      Req.Test.stub(__MODULE__, &json(&1, 412, %{"error" => %{"code" => "stale"}}))
      assert {:error, :stale} = HTTP.update_run(run, %{status: "completed"})
    end

    test "an unreachable far side is :unavailable" do
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :econnrefused))

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unavailable} = HTTP.get_run(Ecto.UUID.generate())
      end)
    end
  end

  describe "what it keeps" do
    defp definition_body,
      do: %{
        "definition" =>
          Atelier.Definition.to_map(
            Atelier.Definition.new!(%{
              agent_key: "a",
              system_prompt: "p",
              model: %{"model" => "m"}
            })
          )
      }

    test "a live definition is asked for again with its ETag, and a 304 is that definition" do
      test = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(test, {:if_none_match, Plug.Conn.get_req_header(conn, "if-none-match")})

        case Plug.Conn.get_req_header(conn, "if-none-match") do
          [~s("v1")] -> Plug.Conn.send_resp(conn, 304, "")
          _ -> conn |> Plug.Conn.put_resp_header("etag", ~s("v1")) |> json(200, definition_body())
        end
      end)

      assert {:ok, %{system_prompt: "p"}} = HTTP.live_definition("a")
      assert_receive {:if_none_match, []}

      assert {:ok, %{system_prompt: "p"}} = HTTP.live_definition("a")
      assert_receive {:if_none_match, [~s("v1")]}
    end

    test "what the far side marks immutable is not asked for twice" do
      counter = :counters.new(1, [])

      Req.Test.stub(__MODULE__, fn conn ->
        :counters.add(counter, 1, 1)

        conn
        |> Plug.Conn.put_resp_header("etag", ~s("v7"))
        |> Plug.Conn.put_resp_header("cache-control", "private, max-age=31536000, immutable")
        |> json(200, definition_body())
      end)

      assert {:ok, _} = HTTP.version_definition("a", 7)
      assert {:ok, _} = HTTP.version_definition("a", 7)
      assert :counters.get(counter, 1) == 1
    end
  end
end
