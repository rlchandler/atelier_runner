defmodule Atelier.Traces.Capture do
  @moduledoc """
  How a trace is recorded: the seam every adapter captures through.

  An adapter calls these from wherever it sees model requests and tool calls,
  and gets storage, redaction, ordering, the timeline and the screens for
  nothing. The shipped Sagents middleware
  (`Atelier.Runtime.Sagents.Observability`) is one caller and has no privileges the
  others lack.

  What an event's payload must contain is `Atelier.Traces.Payload`. This module
  is how it arrives; that one is what it has to look like.

  `start/2`, `emit/3` and `finish/2` are the ordinary path; `fail/3` closes a
  trace that ended badly.

      trace_id = Atelier.Traces.Capture.start(agent_id: "conv-1", kind: "chat", conversation_id: id)
      Atelier.Traces.Capture.emit(trace_id, "llm_interaction", %{"request" => ..., "response" => ...})
      Atelier.Traces.Capture.finish(trace_id, %{"messages" => [...]})

  Every call is fire-and-forget through the Collector and never raises: capture
  that can crash the thing it observes is worse than none.
  """

  alias Atelier.Correlation
  alias Atelier.Correlation.Ambient
  alias Atelier.Traces.Collector
  alias Atelier.Traces.Redactor

  require Logger

  @doc """
  Open a trace and return its id.

  `meta` names who ran (`:agent_id`, `:kind`, `:agent_key`,
  `:agent_version_id`), any declared correlation, and `:delegated`,
  `:parent_trace_id`, `:delegation_call_id` for a delegate's trace. Ambient
  correlation the process carries is read here, so a caller inside a host's
  job does not have to pass the job.
  """
  @spec start(keyword() | map(), map()) :: String.t()
  def start(meta, state \\ %{}) do
    trace_id = Ecto.UUID.generate()
    emit(trace_id, "trace_started", %{"trace" => trace_meta(meta), "state" => state})
    trace_id
  end

  @doc "Record one event on a trace."
  @spec emit(String.t(), String.t(), map()) :: :ok
  def emit(trace_id, type, payload) do
    Collector.record(%{trace_id: trace_id, type: type, payload: payload, at: DateTime.utc_now()})
  rescue
    error ->
      Logger.warning("[atelier] dropped #{type}: #{Exception.message(error)}")
      :ok
  end

  @doc "Close a trace as completed, with its final state."
  @spec finish(String.t(), map()) :: :ok
  def finish(trace_id, state \\ %{}) do
    emit(trace_id, "state_after", Map.put(state, "final?", true))
  end

  @doc "Close a trace as failed."
  @spec fail(String.t(), String.t(), map()) :: :ok
  def fail(trace_id, message, extra \\ %{}) do
    emit(trace_id, "error", Map.merge(extra, %{"source" => "host", "message" => message}))
  end

  @doc false
  # The `trace_started` payload: who ran and what it was about, with every
  # declared correlation field the caller or the process supplied.
  def trace_meta(meta) do
    meta = Map.new(meta)
    ambient = Map.new(Ambient.get())

    correlation =
      Map.new(Correlation.names(), fn name ->
        {to_string(name), stringify_id(Map.get(meta, name) || Map.get(ambient, name))}
      end)

    Map.merge(correlation, %{
      "agent_id" => stringify_id(meta[:agent_id]) || "unknown",
      "agent_key" => meta[:agent_key],
      "agent_version_id" => stringify_id(meta[:agent_version_id]),
      "kind" => to_string(meta[:kind] || "default"),
      "delegated" => meta[:delegated] == true,
      "parent_trace_id" => meta[:parent_trace_id],
      "delegation_call_id" => meta[:delegation_call_id],
      "composition_run_id" => stringify_id(meta[:composition_run_id]),
      "node_run_id" => stringify_id(meta[:node_run_id]),
      "stream" => meta[:stream],
      "iteration" => meta[:iteration],
      "node_label" => meta[:node_label],
      "model" => meta[:model],
      "provider" => meta[:provider]
    })
  end

  @doc false
  def redact(term), do: Redactor.redact(term)

  defp stringify_id(nil), do: nil
  defp stringify_id(value) when is_binary(value), do: value
  defp stringify_id(value) when is_integer(value), do: value
  defp stringify_id(value), do: to_string(value)
end
