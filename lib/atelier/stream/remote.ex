defmodule Atelier.Stream.Remote do
  @moduledoc """
  A runner's link to the host for streams: batches events and sends them.

  Started where the store is remote. Events arrive with a cast and leave in
  batches — every `stream_flush_ms` (30 ms) or every 64 events, whichever comes
  first — so tokens reach a UI in small bursts rather than one frame per token.

  ## Which way they go

    * **A Phoenix channel**, when `config :atelier_runner, stream_socket:` names
      the host's runner socket and `slipstream` is installed
      (`Atelier.Stream.Remote.Channel`). One long-lived connection.
    * **The runner API**, otherwise: `POST /v1/streams/events` through
      `Atelier.Store.HTTP`. No extra dependency; a request per batch.

  With a socket configured, a batch the channel cannot take — not connected
  yet, or reconnecting — goes over the runner API instead, unless
  `stream_fallback: false`.

  ## When it cannot keep up

  The buffer holds at most `stream_buffer` events (2,000). Past that it drops
  the oldest `delta` and `thinking` events — never `done`, `error`, `node`,
  `message`, or a tool call or result — and, once it can send again, tells
  each affected stream with one `gap` event carrying the count. A batch that
  fails is kept and retried with backoff.

  Internal. The public API is `Atelier.Stream`.
  """

  use GenServer

  alias Atelier.Config
  alias Atelier.Store
  alias Atelier.Stream.Counters
  alias Atelier.Stream.Event

  require Logger

  @batch 64
  @droppable [:delta, :thinking]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Hand one event over. Never blocks; a no-op when not running."
  @spec push(Event.t()) :: :ok
  def push(%Event{} = event) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:push, event})
    end
  end

  @doc "Send everything buffered now, and wait. For tests and shutdown."
  @spec flush() :: :ok | {:error, term()}
  def flush do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :flush, 30_000)
    end
  end

  @impl true
  def init(_opts) do
    if Store.local?() do
      :ignore
    else
      Process.flag(:trap_exit, true)
      {:ok, %{buffer: :queue.new(), count: 0, drops: %{}, timer: nil, backoff: 0}}
    end
  end

  @impl true
  def handle_cast({:push, event}, state) do
    state = state |> enqueue(event) |> shed()

    state =
      if state.count >= @batch and state.backoff == 0,
        do: send_now(state),
        else: ensure_timer(state)

    {:noreply, state}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    state = send_now(cancel(state))
    reply = if state.count == 0, do: :ok, else: {:error, :not_sent}
    {:reply, reply, state}
  end

  @impl true
  def handle_info(:flush, state), do: {:noreply, send_now(%{state | timer: nil})}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    # Best effort on the way down: a stopping runner sends its last events.
    send_now(state)
    :ok
  catch
    _, _ -> :ok
  end

  ## Buffer ----------------------------------------------------------------------

  defp enqueue(state, event),
    do: %{state | buffer: :queue.in(event, state.buffer), count: state.count + 1}

  # Over the limit, the oldest token-level event goes, and its stream is owed a
  # `gap`. A buffer of nothing but events that must arrive is allowed to exceed
  # the limit: those are few, and losing one would mislead a listener.
  defp shed(state) do
    if state.count > max_buffer() do
      case drop_oldest_droppable(state.buffer) do
        {:ok, %Event{stream: stream}, buffer} ->
          %{
            state
            | buffer: buffer,
              count: state.count - 1,
              drops: Map.update(state.drops, stream, 1, &(&1 + 1))
          }

        :none ->
          state
      end
    else
      state
    end
  end

  defp drop_oldest_droppable(buffer) do
    list = :queue.to_list(buffer)

    case Enum.find_index(list, &(&1.type in @droppable)) do
      nil -> :none
      i -> {:ok, Enum.at(list, i), :queue.from_list(List.delete_at(list, i))}
    end
  end

  ## Sending ---------------------------------------------------------------------

  defp send_now(%{count: 0, drops: drops} = state) when drops == %{}, do: cancel(state)

  defp send_now(state) do
    state = cancel(state)
    gaps = Enum.map(state.drops, fn {stream, n} -> gap(stream, n) end)
    events = gaps ++ :queue.to_list(state.buffer)

    case deliver(Enum.map(events, &Event.to_map/1)) do
      :ok ->
        %{state | buffer: :queue.new(), count: 0, drops: %{}, backoff: 0}

      {:error, reason} ->
        backoff = min(max(state.backoff * 2, 250), 5_000)

        if state.backoff == 0,
          do: Logger.warning("[atelier] could not send stream events: #{inspect(reason)}")

        %{state | backoff: backoff, timer: Process.send_after(self(), :flush, backoff)}
    end
  end

  defp gap(stream, dropped) do
    %Event{
      stream: stream,
      type: :gap,
      data: %{"dropped" => dropped},
      seq: Counters.next(stream),
      at: DateTime.utc_now()
    }
  end

  # The channel when there is one and it is joined; the runner API otherwise,
  # or when the channel cannot take this batch and falling back is allowed.
  defp deliver(events) do
    case channel_push(events) do
      :ok ->
        :ok

      {:error, :no_channel} ->
        http_post(events)

      {:error, reason} ->
        if Config.env(:stream_fallback, true), do: http_post(events), else: {:error, reason}
    end
  end

  # Through `apply/3`: the channel module is compiled only where `slipstream`
  # is installed, and a direct call would warn everywhere else.
  defp channel_push(events) do
    channel = Atelier.Stream.Remote.Channel

    if Code.ensure_loaded?(channel) and Process.whereis(channel),
      do: apply(channel, :push_batch, [events]),
      else: {:error, :no_channel}
  end

  defp http_post(events) do
    store = Store.impl()

    if Config.exports?(store, :post_stream_events, 1),
      do: store.post_stream_events(events),
      else: {:error, :no_transport}
  end

  defp ensure_timer(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :flush, Config.env(:stream_flush_ms, 30))}

  defp ensure_timer(state), do: state

  defp cancel(%{timer: nil} = state), do: state

  defp cancel(%{timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | timer: nil}
  end

  defp max_buffer, do: Config.env(:stream_buffer, 2_000)
end
