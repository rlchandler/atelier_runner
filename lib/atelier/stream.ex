defmodule Atelier.Stream do
  @moduledoc """
  What an agent is doing, as it does it — to whoever is listening.

  Ask for a stream wherever something runs:

      Atelier.Runner.run(subject, definition, input, stream: "conv-123")
      Atelier.Runner.run_composition(version, input, stream: true)   # the run's own id
      Atelier.Runner.build_agent("support", stream: "conv-123")

  and listen where the database is, from a LiveView or anything else on the
  host's PubSub:

      Atelier.Stream.subscribe("conv-123")

      def handle_info({:atelier_stream, "conv-123", %Atelier.Stream.Event{} = event}, socket)

  Events are `Atelier.Stream.Event`s: deltas, tool calls and results, whole
  messages, composition node changes, and a closing `done` or `error`.

  ## Where an event goes

  Where the store is the database (`Atelier.Store.Ecto`), straight onto the
  host's `Phoenix.PubSub`. Where it is remote (`Atelier.Store.HTTP`, a runner in
  a sandbox), to `Atelier.Stream.Remote`, which batches events and sends them
  to the host over a Phoenix channel or the runner API; the host re-broadcasts
  them on its PubSub. Either way a listener subscribes to the same topic and
  cannot tell where the agent ran.

  ## What a stream promises

  Best effort. Nothing in a stream is stored — the run and its trace are the
  record — so an event lost to a dropped connection costs a flicker in a UI and
  nothing else. Events are numbered per stream (`seq`); where the runner had to
  shed some it says so with a `gap`. `done` or `error` closes a stream, and a
  listener that needs the exact final text reads the recorded run then.

  `tool_call` arguments and `tool_result` bodies are redacted when the `redact`
  switch is on, as capture redacts them, and a result is cut at
  `config :atelier_runner, stream_result_bytes:` (16 KB by default).
  """

  alias Atelier.Config
  alias Atelier.Observability
  alias Atelier.Store
  alias Atelier.Stream.Counters
  alias Atelier.Stream.Event
  alias Atelier.Stream.Remote
  alias Atelier.Traces.Redactor

  @topic_prefix "atelier:stream:"

  @typedoc "Who is listening: a name the caller chose, or a run's id."
  @type stream :: String.t()

  @typedoc "Where an event came from."
  @type meta :: [run_id: String.t(), node_id: String.t(), iteration: pos_integer()]

  @doc "The PubSub topic a stream's events are broadcast on."
  @spec topic(stream()) :: String.t()
  def topic(stream) when is_binary(stream), do: @topic_prefix <> stream

  @doc """
  Listen to a stream on the host's PubSub. Events arrive as
  `{:atelier_stream, stream, %Atelier.Stream.Event{}}`.
  """
  @spec subscribe(stream()) :: :ok | {:error, term()}
  def subscribe(stream), do: Phoenix.PubSub.subscribe(Config.pubsub!(), topic(stream))

  @doc "Stop listening."
  @spec unsubscribe(stream()) :: :ok
  def unsubscribe(stream), do: Phoenix.PubSub.unsubscribe(Config.pubsub!(), topic(stream))

  @doc """
  The stream a `:stream` option names: a string as given, `true` for `run_id`,
  anything else for none. Raises on a name `Atelier.Stream.Event.valid_stream?/1`
  refuses, rather than streaming to a topic nobody can subscribe to.
  """
  @spec resolve(term(), String.t() | nil) :: stream() | nil
  def resolve(nil, _run_id), do: nil
  def resolve(false, _run_id), do: nil
  def resolve(true, run_id) when is_binary(run_id), do: run_id

  def resolve(true, nil),
    do: raise(ArgumentError, "stream: true needs a run to take its name from; pass a name")

  def resolve(stream, _run_id) when is_binary(stream) do
    if Event.valid_stream?(stream),
      do: stream,
      else:
        raise(
          ArgumentError,
          "#{inspect(stream)} is not a stream name: 1–128 of letters, digits, - _ . :"
        )
  end

  @doc """
  Emit one event. Never blocks and never raises: a stream that cannot be
  delivered is dropped, and the agent carries on.

  `type` and `data` are as `Atelier.Stream.Event` documents; `meta` says where
  it came from.
  """
  @spec emit(stream() | nil, Event.type(), map(), meta()) :: :ok
  def emit(stream, type, data \\ %{}, meta \\ [])
  def emit(nil, _type, _data, _meta), do: :ok

  def emit(stream, type, data, meta) do
    event = %Event{
      stream: stream,
      type: type,
      data: prepare(type, data),
      seq: Counters.next(stream),
      run_id: meta[:run_id],
      node_id: meta[:node_id],
      iteration: meta[:iteration],
      at: DateTime.utc_now()
    }

    deliver(event)

    # A closed stream's counter is not needed again; keeping it would grow the
    # table by one entry per run, forever.
    if type in [:done, :error], do: Counters.forget(stream)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc """
  The function a runtime is handed as `:on_event`: called with `{type, data}`
  for each thing the agent does, it emits that onto `stream` with `meta`.
  """
  @spec emitter(stream(), meta()) :: ({Event.type(), map()} -> :ok)
  def emitter(stream, meta \\ []) do
    fn {type, data} -> emit(stream, type, data, meta) end
  end

  @doc """
  Close a stream a host ran itself — an agent from `build_agent/2`, executed by
  the host, whose end only the host knows.
  """
  @spec done(stream(), String.t()) :: :ok
  def done(stream, status \\ "completed"), do: emit(stream, :done, %{"status" => status})

  @doc "Close a stream as failed. See `done/2`."
  @spec error(stream(), String.t()) :: :ok
  def error(stream, message), do: emit(stream, :error, %{"message" => message})

  @doc """
  Broadcast an event on this node's PubSub, as is. What the runner API's relay
  calls with events that arrived from a runner.
  """
  @spec broadcast(Event.t()) :: :ok
  def broadcast(%Event{stream: stream} = event) do
    case Config.pubsub() do
      nil -> :ok
      pubsub -> Phoenix.PubSub.broadcast(pubsub, topic(stream), {:atelier_stream, stream, event})
    end
  end

  # Here, or to the runner's link to the host. A runner with neither — no
  # PubSub and no link — has nowhere to send it.
  defp deliver(event) do
    if Store.local?(), do: broadcast(event), else: Remote.push(event)
  end

  ## Redaction and size ----------------------------------------------------------

  @doc false
  # What a tool's arguments and result look like once they may leave the agent:
  # redacted when the switch is on, and a result cut at the configured size.
  def prepare(:tool_call, data) do
    if Observability.redact?(),
      do: Map.update(data, "arguments", nil, &Redactor.redact/1),
      else: data
  end

  def prepare(:tool_result, data) do
    result = data["result"]
    result = if Observability.redact?(), do: Redactor.redact(result), else: result
    {result, truncated?} = cap(result)
    data |> Map.put("result", result) |> Map.put("truncated?", truncated?)
  end

  def prepare(_type, data), do: data

  defp cap(nil), do: {nil, false}

  defp cap(result) do
    max = Config.env(:stream_result_bytes, 16_384)
    text = if is_binary(result), do: result, else: Jason.encode!(result)

    if byte_size(text) > max,
      do: {safe_prefix(text, max), true},
      else: {result, false}
  rescue
    _ -> {inspect(result, limit: 50), true}
  end

  # Cut at a byte count without splitting a UTF-8 character in two.
  defp safe_prefix(text, max) do
    prefix = binary_part(text, 0, max)
    if String.valid?(prefix), do: prefix, else: safe_prefix(text, max - 1)
  end
end
