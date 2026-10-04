if Code.ensure_loaded?(Slipstream) do
  defmodule Atelier.Stream.Remote.Channel do
    @moduledoc """
    The Phoenix channel a runner streams over, when `slipstream` is installed
    and `config :atelier_runner, stream_socket:` names the host's runner socket:

        config :atelier_runner,
          stream_socket: "wss://my-app.fly.dev/atelier/runner_socket/websocket"

    Authenticated with the store's key, sent as the `x-atelier-runner-key`
    header. Joins `"runner:stream"` and pushes `"events"` batches; Slipstream
    reconnects and rejoins with backoff on its own. While it is not joined,
    `push_batch/1` says so and `Atelier.Stream.Remote` sends the batch over the
    runner API instead.

    The same URL rule as the HTTP store: `ws://` only to a private host
    (`*.internal`, `*.flycast`, localhost) unless `allow_insecure: true`.

    Internal. The public API is `Atelier.Stream`.
    """

    use Slipstream, restart: :permanent

    alias Atelier.Config
    alias Atelier.Store

    require Logger

    @topic "runner:stream"

    def start_link(opts \\ []) do
      Slipstream.start_link(__MODULE__, opts, name: __MODULE__)
    end

    @doc "Push a batch of encoded events, or say why not."
    @spec push_batch([map()]) :: :ok | {:error, term()}
    def push_batch(events) do
      GenServer.call(__MODULE__, {:push, events}, 5_000)
    catch
      :exit, _ -> {:error, :channel_down}
    end

    @impl Slipstream
    def init(_opts) do
      with false <- Store.local?(),
           url when is_binary(url) <- Config.env(:stream_socket),
           :ok <- check_url(url) do
        key = Keyword.get(Config.store_opts(), :key, "")

        socket =
          connect!(
            uri: url,
            headers: [{"x-atelier-runner-key", key}],
            reconnect_after_msec: [250, 500, 1_000, 2_000, 5_000],
            rejoin_after_msec: [250, 500, 1_000, 2_000, 5_000]
          )

        {:ok, socket}
      else
        _ -> :ignore
      end
    end

    @impl Slipstream
    def handle_connect(socket), do: {:ok, join(socket, @topic)}

    @impl Slipstream
    def handle_join(@topic, _reply, socket), do: {:ok, socket}

    @impl Slipstream
    def handle_call({:push, events}, _from, socket) do
      if joined?(socket, @topic) do
        case push(socket, @topic, "events", %{"events" => events}) do
          {:ok, _ref} -> {:reply, :ok, socket}
          {:error, reason} -> {:reply, {:error, reason}, socket}
        end
      else
        {:reply, {:error, :not_joined}, socket}
      end
    end

    @impl Slipstream
    def handle_disconnect(reason, socket) do
      Logger.debug("[atelier] stream socket disconnected: #{inspect(reason)}")

      case reconnect(socket) do
        {:ok, socket} -> {:ok, socket}
        {:error, reason} -> {:stop, reason, socket}
      end
    end

    defp check_url(url) do
      uri = URI.parse(url)

      private? =
        uri.host in ["localhost", "127.0.0.1", "::1"] or
          String.ends_with?(uri.host || "", [".internal", ".flycast"])

      if uri.scheme == "ws" and not private? and
           not Keyword.get(Config.store_opts(), :allow_insecure, false) do
        raise ArgumentError,
              "Atelier.Stream.Remote.Channel will not send its key over plain ws:// to " <>
                "#{uri.host}; use wss://, a private address, or allow_insecure: true"
      end

      :ok
    end
  end
end
