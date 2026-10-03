defmodule Atelier.Files.Uploader do
  @moduledoc """
  Sends the far side the files tools write here, so the builder can show them.

  A runner in a sandbox writes to its own disk, which the builder's screens
  cannot read. When the store is remote and the host has said which tools write
  files (`Atelier.Files`), this watches the trace as it is captured: a
  `tool_call` says what was asked, the matching `tool_result` says it happened,
  `Atelier.Files.written/3` names the files, the host's `read/1` reads them, and
  `Atelier.Store.put_file/3` uploads them under the trace and the run.

  Off the agent's path entirely: the Collector hands events over with a cast,
  and an upload that fails is logged and dropped rather than retried forever.
  A file larger than the far side accepts is skipped, and the log says so.

  Not started where the store is the database — the screens read the disk
  directly there.

  Internal. The public API is `Atelier.Runner`.
  """

  use GenServer

  alias Atelier.Config
  alias Atelier.Files
  alias Atelier.Store

  require Logger

  # Traces whose meta and pending calls are remembered. Bounded so a runner that
  # never sees some traces finish does not grow without limit.
  @trace_limit 1_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Hand one captured event over. Never blocks; a no-op when not running."
  @spec observe(map()) :: :ok
  def observe(event) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:event, event})
    end
  end

  @doc "Wait for every upload handed over so far. For tests."
  @spec flush() :: :ok
  def flush do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :flush, 30_000)
    end
  end

  @impl true
  def init(_opts) do
    if Store.local?(), do: :ignore, else: {:ok, %{runs: %{}, calls: %{}}}
  end

  @impl true
  def handle_cast({:event, event}, state) do
    {:noreply, if(Files.enabled?(), do: handle_event(event, state), else: state)}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, state}

  defp handle_event(%{type: "trace_started", trace_id: trace_id, payload: payload}, state) do
    run_id = get_in(payload, ["trace", "node_run_id"])
    %{state | runs: bounded_put(state.runs, trace_id, run_id)}
  end

  defp handle_event(%{type: "tool_call", trace_id: trace_id, payload: payload}, state) do
    key = {trace_id, payload["call_id"] || payload["name"]}
    %{state | calls: bounded_put(state.calls, key, {payload["name"], payload["arguments"]})}
  end

  defp handle_event(%{type: "tool_result", trace_id: trace_id, payload: payload}, state) do
    key = {trace_id, payload["call_id"] || payload["name"]}

    case Map.pop(state.calls, key) do
      {nil, _calls} ->
        state

      {{name, arguments}, calls} ->
        upload(name, arguments, payload["result"], trace_id, state.runs[trace_id])
        %{state | calls: calls}
    end
  end

  defp handle_event(%{type: type, trace_id: trace_id}, state) when type in ["error"] do
    forget(state, trace_id)
  end

  defp handle_event(
         %{type: "state_after", trace_id: trace_id, payload: %{"final?" => true}},
         state
       ),
       do: forget(state, trace_id)

  defp handle_event(_event, state), do: state

  defp upload(tool, arguments, result, trace_id, run_id) do
    for file <- Files.written(tool, arguments, result) do
      case content_of(file) do
        {:ok, content} ->
          meta = %{trace_id: trace_id, run_id: run_id, content_type: content_type(file.path)}

          case Store.put_file(file.path, content, meta) do
            {:ok, _stored} ->
              :ok

            {:error, reason} ->
              Logger.warning("[atelier] could not upload #{file.path}: #{inspect(reason)}")
          end

        {:error, reason} ->
          Logger.warning("[atelier] could not read #{file.path} to upload: #{inspect(reason)}")
      end
    end

    :ok
  rescue
    error -> Logger.warning("[atelier] upload after #{tool} failed: #{Exception.message(error)}")
  end

  # The disk first — what is there now is what the builder should show — and
  # what the call was asked to write when the disk will not say.
  defp content_of(%{path: path, content: captured}) do
    case Config.files() && Config.files().read(path) do
      {:ok, content} when is_binary(content) -> {:ok, content}
      _ when is_binary(captured) -> {:ok, captured}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unreadable}
    end
  end

  defp content_type(path) do
    case Path.extname(path) do
      ext when ext in [".json"] ->
        "application/json"

      ext when ext in [".md", ".txt", ".tf", ".hcl", ".ex", ".exs", ".yml", ".yaml", ".toml"] ->
        "text/plain"

      _ ->
        "application/octet-stream"
    end
  end

  defp forget(state, trace_id) do
    %{
      state
      | runs: Map.delete(state.runs, trace_id),
        calls: Map.reject(state.calls, fn {{id, _call}, _} -> id == trace_id end)
    }
  end

  defp bounded_put(map, key, value) do
    map =
      if map_size(map) >= @trace_limit,
        do: Map.new(Enum.drop(map, div(@trace_limit, 2))),
        else: map

    Map.put(map, key, value)
  end
end
