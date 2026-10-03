defmodule Atelier.Engine.Driver do
  @moduledoc """
  The loop between nodes, with the decisions left to you.

  `Engine.run/3` drives a composition to its end and makes every decision
  itself. That is the right answer until one of those decisions is yours —
  where the run is stored, whether a gate has been approved, what a failure
  means, whether to retry now or park until morning. Implement this and the
  loop is still ours; the decisions become yours.

      defmodule MyApp.Build.Driver do
        use Atelier.Engine.Driver

        @impl true
        def composition_run(build), do: {:ok, Atelier.run(build.run_id)}

        @impl true
        def reload(build), do: MyApp.Builds.get!(build.id)

        @impl true
        def approved?(build, _run, node), do: MyApp.Builds.approved?(build, node["id"])

        @impl true
        def on_failed(build, _run, node, reason), do: MyApp.Builds.fail(build, node, reason)
      end

      Atelier.Engine.Driver.drive(MyApp.Build.Driver, build)

  Every callback takes the host's own record first, because every one of these
  decisions is about the host's row rather than about the run: whether a person
  approved *this build*, what to write on it when the composition parks. The
  record is re-read through `reload/1` between nodes, so a gate consulted after
  a node that took minutes reads a current row.

  Replaces the chain driver this library shipped before, with two differences
  that matter: `approved?/3` takes the node, because a gate holds its own node
  and approving one never opens another; and a pattern may declare events of
  its own, so a swarm can report a handoff without every driver learning that
  vocabulary.
  """

  alias Atelier.Engine
  alias Atelier.Schema.Run

  @typedoc "Whatever the host passes through: a struct, an id, a tuple."
  @type host :: term()

  @doc "The composition run this host is driving."
  @callback composition_run(host()) :: {:ok, Run.t()} | {:error, term()}

  @doc "Re-read the host's own record. Called between nodes."
  @callback reload(host()) :: host()

  @doc "Whether this node's gate has been approved. Per node, never per run."
  @callback approved?(host(), run :: Run.t(), node :: map()) :: boolean()

  @doc "Who approved it, for the record."
  @callback approver(host(), run :: Run.t(), node :: map()) :: term()

  @doc "A gate is holding the run. `drive/3` returns `{:ok, :gated}` after this."
  @callback on_gate(host(), run :: Run.t(), node :: map()) :: any()

  @doc "Every node is done."
  @callback on_done(host(), run :: Run.t()) :: any()

  @doc """
  A node failed.

  Answer `:retry` to run it again in this loop, `{:retry, reason}` when something
  else will come back for it — a job queue, a person — which reopens the run and
  ends the loop with `{:error, reason}`, or anything else to stop.
  """
  @callback on_failed(host(), run :: Run.t(), node :: map(), reason :: term()) :: :retry | any()

  @doc "An event a pattern declared — `:handoff` for a swarm, `:critique` for a reflection."
  @callback on_event(host(), event :: atom(), run :: Run.t(), payload :: map()) :: any()

  @optional_callbacks reload: 1,
                      approved?: 3,
                      approver: 3,
                      on_gate: 3,
                      on_done: 2,
                      on_failed: 4,
                      on_event: 4

  defmacro __using__(_opts) do
    quote do
      @behaviour Atelier.Engine.Driver

      @impl true
      def reload(host), do: host

      @impl true
      def approved?(_host, _run, _node), do: false

      @impl true
      def approver(_host, _run, _node), do: nil

      @impl true
      def on_gate(_host, _run, _node), do: :ok

      @impl true
      def on_done(_host, _run), do: :ok

      @impl true
      def on_failed(_host, _run, _node, _reason), do: :stop

      @impl true
      def on_event(_host, _event, _run, _payload), do: :ok

      defoverridable reload: 1,
                     approved?: 3,
                     approver: 3,
                     on_gate: 3,
                     on_done: 2,
                     on_failed: 4,
                     on_event: 4
    end
  end

  @doc """
  Drive `host`'s composition run to its end, its gate, or its failure.

  A gate stops the loop unless the driver says it is approved, in which case
  the approval is recorded against that node and the run goes on. Approving one
  gate never opens another.
  """
  @spec drive(module(), host(), keyword()) :: {:ok, :done | :gated} | {:error, term()}
  def drive(module, host, opts \\ []) do
    with {:ok, run} <- module.composition_run(host), do: loop(module, host, run, opts)
  end

  defp loop(module, host, run, opts) do
    case Engine.advance(run, opts) do
      {:advanced, next} ->
        loop(module, module.reload(host), next, opts)

      {:done, finished} ->
        module.on_done(host, finished)
        {:ok, :done}

      {:gated, gated, node} ->
        host = module.reload(host)

        if module.approved?(host, gated, node) do
          {:ok, approved} = Engine.approve(gated, node, module.approver(host, gated, node))
          loop(module, host, approved, opts)
        else
          module.on_gate(host, gated, node)
          {:ok, :gated}
        end

      {:failed, failed, node, reason} ->
        case module.on_failed(host, failed, node, reason) do
          # Again, now, in this loop.
          :retry ->
            loop(module, module.reload(host), Engine.retry(failed), opts)

          # Again, but not here: the host has a job queue and will come back. The
          # run is reopened before the loop ends, so the next attempt resumes at
          # the node that failed instead of finding a run marked `error` and
          # starting over — and so a dashboard does not show a terminal state for
          # a run that is going to be tried again.
          {:retry, _later} ->
            Engine.retry(failed)
            {:error, reason}

          _stop ->
            {:error, reason}
        end
    end
  end
end
