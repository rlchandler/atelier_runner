defmodule Atelier.Traces.Collector do
  @moduledoc """
  The single writer for captured agent events.

  Agents `record/1` here and move on — they never await a write, so capture
  cannot add latency to a model turn. The Collector assigns the per-trace
  `seq` and batches the writes, which go through `Atelier.Store` — the host's
  database in-process, or the runner API from a sandbox. The store rolls the
  trace up and tells the live screens; a write is idempotent on `(trace_id,
  seq)`, so a batch retried after a lost answer cannot double anything.

  ## Backpressure

  A cast is unbounded, so a traffic spike can grow this mailbox faster than
  the database drains it. Above the high-water mark (`:collector_high_water`)
  the Collector **drops events and counts the drops**, marking the affected
  traces, rather than growing without limit. Shedding load beats taking the
  application down with it — and a trace that lost events says so, because a
  silently incomplete trace is a trap.

  ## The seq counters are a cache

  `seq` is unique per trace in the database, so the in-memory counters cannot be
  the only record of where a trace is: a restarted Collector would start a live
  trace back at `0` and collide. They are a bounded cache over
  `Atelier.Store.next_trace_seq/1` instead — a miss costs one query, and being able
  to miss is what lets the cache be bounded at all. A node that has served a
  million traces holds counters for a bounded recent set of them, not for all
  million.

  It also applies cluster-wide switch changes broadcast by
  `Atelier.Observability.set/2`.

  Internal. The public API is `Atelier`.
  """

  use GenServer

  alias Atelier.Config
  alias Atelier.Observability
  alias Atelier.Store

  require Logger

  # Flush when either threshold trips, whichever comes first.
  @batch_size 50
  @flush_interval_ms 250

  # How many traces' seq counters to keep. Two generations of this, so memory is
  # bounded at roughly twice the limit and eviction is a pointer swap rather than
  # a scan: when the live generation fills, it becomes the old one and the old
  # one is dropped. A trace whose counter was dropped is not broken, it is one
  # query slower — see "The seq counters are a cache" above.
  @seq_cache_limit 10_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Record one event. Fire-and-forget; never blocks the caller.

  `event` is `%{trace_id, type, payload}`, optionally `at`; `seq` is assigned
  here so ordering is global per trace rather than dependent on arrival.
  """
  @spec record(map()) :: :ok
  def record(event) do
    GenServer.cast(__MODULE__, {:record, event})
  catch
    # Capture must never break an agent, even if the Collector is restarting or
    # absent (a unit test without the supervision tree).
    :exit, _ -> :ok
  end

  @doc "Flush pending events synchronously. For tests and shutdown."
  @spec flush() :: :ok
  def flush, do: GenServer.call(__MODULE__, :flush, 15_000)

  @doc "Collector stats: pending, written, dropped, and the mailbox depth."
  @spec stats() :: map()
  def stats, do: GenServer.call(__MODULE__, :stats)

  @impl true
  def init(_opts) do
    case Config.pubsub() do
      nil -> :ok
      pubsub -> Phoenix.PubSub.subscribe(pubsub, Observability.settings_topic())
    end

    Process.flag(:trap_exit, true)

    {:ok,
     %{
       buffer: [],
       seqs: %{},
       cold_seqs: %{},
       timer: nil,
       written: 0,
       dropped: 0,
       drops_by_trace: %{}
     }}
  end

  @impl true
  def handle_cast({:record, event}, state) do
    # Files a tool wrote travel to a remote store beside the trace that names
    # them; the uploader is not running where the store is the database.
    Atelier.Files.Uploader.observe(event)

    cond do
      overloaded?() -> {:noreply, drop(state, event)}
      duplicate_trace_started?(state, event) -> {:noreply, state}
      true -> {:noreply, state |> buffer(event) |> maybe_flush()}
    end
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, do_flush(state)}

  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       pending: length(state.buffer),
       written: state.written,
       dropped: state.dropped,
       queue: message_queue_len()
     }, state}
  end

  @impl true
  def handle_info(:flush, state), do: {:noreply, do_flush(state)}

  # Our own node already applied this synchronously in `set/2`; re-applying it
  # on delivery would let an in-flight message undo a later reset.
  def handle_info({:atelier_observability, origin, _key, _value}, state) when origin == node(),
    do: {:noreply, state}

  def handle_info({:atelier_observability, _origin, key, value}, state) do
    Observability.put_local(key, value)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    # Best-effort final flush. On shutdown the repo may already be down, and
    # losing a partial batch of debug events is not worth a crash report on the
    # way out.
    do_flush(state)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  ## Internal -----------------------------------------------------------------

  defp buffer(state, event) do
    {seq, state} = next_seq(state, event.trace_id)

    entry = %{
      trace_id: event.trace_id,
      seq: seq,
      type: event.type,
      payload: event[:payload] || %{},
      inserted_at: event[:at] || DateTime.utc_now()
    }

    %{state | buffer: [entry | state.buffer]} |> ensure_timer()
  end

  # A trace opens exactly once. The middleware's two entry points are disjoint
  # by construction, so this should not fire — it is here so the invariant
  # holds structurally rather than by reasoning about which hooks a given
  # execution path happens to call.
  defp duplicate_trace_started?(state, %{type: "trace_started", trace_id: trace_id}) do
    case seq_cached(state, trace_id) do
      {:ok, next} -> next > 0
      # Not "no", but "not known here" — a counter can be evicted, and after a
      # restart none is held at all. The stored rows are what the answer comes
      # from then, which is the same source `next_seq/2` trusts.
      :error -> stored_next_seq(trace_id) > 0
    end
  end

  defp duplicate_trace_started?(_state, _event), do: false

  # A hit in either generation, or the stored high-water mark. The pending buffer
  # is counted in, because those rows are not written yet and the query cannot
  # see them.
  defp next_seq(state, trace_id) do
    seq =
      case seq_cached(state, trace_id) do
        {:ok, seq} -> seq
        :error -> stored_next_seq(trace_id) + pending_for(state.buffer, trace_id)
      end

    {seq, remember_seq(state, trace_id, seq + 1)}
  end

  # What the store has. A store that cannot answer leaves the counter at 0 and
  # the write to settle it: an event that collides with a stored one is skipped
  # rather than doubled, so the cost of guessing low is that event.
  defp stored_next_seq(trace_id) do
    case Store.next_trace_seq(trace_id) do
      {:ok, seq} -> seq
      {:error, _reason} -> 0
    end
  rescue
    # A store that raises — a database connection lost mid-query — is a store
    # that cannot answer, and the Collector outliving it is the point.
    _ -> 0
  catch
    :exit, _ -> 0
  end

  defp seq_cached(%{seqs: seqs, cold_seqs: cold}, trace_id) do
    case Map.fetch(seqs, trace_id) do
      {:ok, seq} -> {:ok, seq}
      :error -> Map.fetch(cold, trace_id)
    end
  end

  defp pending_for(buffer, trace_id),
    do: Enum.count(buffer, &(&1.trace_id == trace_id))

  # Generational eviction: the live map fills, becomes the old one, and the
  # previous old one is dropped. Bounded without a scan and without tracking
  # access order.
  defp remember_seq(state, trace_id, next) do
    seqs = Map.put(state.seqs, trace_id, next)

    if map_size(seqs) > @seq_cache_limit,
      do: %{state | seqs: %{}, cold_seqs: seqs},
      else: %{state | seqs: seqs}
  end

  defp maybe_flush(%{buffer: buffer} = state) when length(buffer) >= @batch_size,
    do: do_flush(state)

  defp maybe_flush(state), do: state

  defp do_flush(%{buffer: []} = state), do: cancel_timer(state)

  defp do_flush(state) do
    events = Enum.reverse(state.buffer)

    case Store.write_trace_events(events) do
      {:ok, written} ->
        flush_drops(state)

        state
        |> cancel_timer()
        |> Map.merge(%{buffer: [], written: state.written + written, drops_by_trace: %{}})

      {:error, reason} ->
        salvage(state, events, inspect(reason))
    end
  rescue
    # An unwritable row raises rather than returning an error — `insert!` inside
    # the transaction — and a repo that is simply unavailable raises too. Both
    # arrive here, and both are worth one salvage pass: the first loses one
    # event, the second loses all of them either way.
    error ->
      salvage(state, Enum.reverse(state.buffer), Exception.message(error))
  end

  # One bad event used to cost the whole batch. `write_batch/1` is a single
  # transaction, so fifty events from forty healthy traces went down with one
  # unwritable row. Retry them one at a time: the failure is nearly always
  # specific to one event, and a batch of one either lands or is the event to
  # drop.
  defp salvage(state, events, reason) do
    Logger.error(
      "[atelier] trace batch write failed, retrying #{length(events)} singly: " <> reason
    )

    {written, dropped} = retry_singly(events)
    flush_drops(state)

    state
    |> cancel_timer()
    |> Map.merge(%{
      buffer: [],
      written: state.written + written,
      dropped: state.dropped + dropped,
      drops_by_trace: %{}
    })
  end

  # Each event on its own, so a batch failure costs only the events that caused
  # it. Losing observability data still beats crashing the writer and taking the
  # next batch too, which is why nothing here raises — including per event, since
  # an unwritable row raises rather than returning an error.
  defp retry_singly(events) do
    Enum.reduce(events, {0, 0}, fn event, {written, dropped} ->
      case write_one(event) do
        {:ok, count} ->
          {written + count, dropped}

        {:error, reason} ->
          Logger.warning("[atelier] dropping one trace event: #{reason}")
          {written, dropped + 1}
      end
    end)
  end

  defp write_one(event) do
    case Store.write_trace_events([event]) do
      {:ok, count} -> {:ok, count}
      other -> {:error, inspect(other)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  # Drops are recorded against the trace so the screens can mark it incomplete.
  defp drop(state, event) do
    %{
      state
      | dropped: state.dropped + 1,
        drops_by_trace: Map.update(state.drops_by_trace, event.trace_id, 1, &(&1 + 1))
    }
  end

  defp flush_drops(%{drops_by_trace: drops}) when map_size(drops) == 0, do: :ok

  defp flush_drops(%{drops_by_trace: drops}) do
    Logger.warning("[atelier] shed #{Enum.sum(Map.values(drops))} trace events under load")
    Enum.each(drops, fn {trace_id, count} -> Store.record_trace_drops(trace_id, count) end)
  end

  defp overloaded?, do: message_queue_len() > Config.setting(:collector_high_water)

  defp message_queue_len do
    case Process.info(self(), :message_queue_len) do
      {:message_queue_len, len} -> len
      nil -> 0
    end
  end

  defp ensure_timer(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :flush, @flush_interval_ms)}

  defp ensure_timer(state), do: state

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(%{timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | timer: nil}
  end
end
