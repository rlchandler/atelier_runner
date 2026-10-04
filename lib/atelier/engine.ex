defmodule Atelier.Engine do
  @moduledoc """
  Runs a composition: which nodes are ready, claiming one, running it, and
  merging what it produced.

  One engine for every pattern. A chain, a router, a supervisor and a
  parallel-and-judge differ in their topology and in which topologies their
  pattern allows — not in how a node is gated, retried, recorded or traced.
  Those are implemented once, here, which is the whole reason the pattern
  library is additive rather than a dozen runners each with its own bugs.

  ## Driving it

  Four levels of involvement, and all four are supported deliberately:

      # 1. Run it and read the result.
      {:ok, run} = Engine.run(composition, input)

      # 2. Drive the loop yourself, which is how you use your own job queue.
      {:ok, run} = Engine.start(composition, input)
      case Engine.ready(run) do
        []      -> :done
        [node]  -> Engine.advance(run, node)
        nodes   -> Enum.each(nodes, &enqueue/1)   # your queue, your concurrency
      end

      # 3. `Atelier.Engine.Driver`, where we write the loop and you make the
      #    decisions — approve, retry, park, give up.
      #
      # 4. `Atelier.Engine.Host`, orthogonal to all three: what you inject into
      #    each node — context, agent options, verifications, side effects.

  ## Claiming

  A node's run row *is* its claim, taken by inserting it against a unique index
  on `(parent_run_id, node_id, iteration)`. Two drivers, or two tasks in one
  fan-out, race to insert and exactly one wins; the loser reads the constraint
  violation and knows the node is taken. Atomic without a lock, and the
  evidence stays: the run that claimed the node is the run that happened.

  This is not defensive. `run/3` executes a ready set concurrently, so two
  tasks reaching one node is the ordinary case rather than a rare race.

  ## Concurrency

  A fan-out runs at once, capped by `:max_concurrency`. The nodes run in
  spawned tasks; the **merge happens in one process**, because two nodes
  writing disjoint keys would still race on the state map itself.

  ## Where the run is stored

  Every read and write goes through `Atelier.Store`, so the engine runs the same
  against the host's database and against a runner API across a network. Two
  things follow from the second:

    * A write is checked against what the caller read (`lock_version`). Two
      drivers on one run — two runners, or a runner and a retry — cannot silently
      overwrite each other: the loser reads the run again and re-applies its
      change to what is there now.
    * A store that stops answering raises `Atelier.Store.Error` inside a step,
      and `run/3` and `drive/2` answer `{:error, reason}` with the run left as
      stored — never half a node recorded.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Compositions.Condition
  alias Atelier.Compositions.Topology
  alias Atelier.Engine.Host
  alias Atelier.Engine.State
  alias Atelier.Schema.Run
  alias Atelier.Store
  alias Atelier.Subject

  @type outcome ::
          {:advanced, Run.t()}
          | {:done, Run.t()}
          | {:gated, Run.t(), map()}
          | {:failed, Run.t(), map(), term()}

  @doc """
  Begin a run of `version` over `input`.

  The run row is the composition run; each node's run points back at it.
  """
  @spec start(map(), map(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def start(version, input, opts \\ []) do
    subject =
      Keyword.get_lazy(opts, :subject, fn -> Subject.composition(version.composition_id) end)

    # Chosen here rather than by the insert, so `stream: true` can name the
    # stream after the run before the run exists.
    id = Ecto.UUID.generate()
    stream = Atelier.Stream.resolve(Keyword.get(opts, :stream), id)

    execution = %{
      "composition_version_id" => version.id,
      "pattern" => version.pattern,
      "state" => State.new(input),
      "completed" => %{},
      "skipped" => %{},
      "iterations" => %{},
      "approved" => [],
      "log" => [],
      "mode" => to_string(Keyword.get(opts, :mode, :replay)),
      "trusted" => Keyword.get(opts, :trusted, false) == true,
      "tool_stubs" => Keyword.get(opts, :tool_stubs, %{}),
      "max_concurrency" => Keyword.get(opts, :max_concurrency),
      # Kept on the run, so every later drive — another job, another runner,
      # an `Atelier.Engine.Driver` picking it up — streams to the same place
      # without being told.
      "stream" => stream
    }

    attrs =
      subject
      |> Subject.columns()
      |> Map.merge(%{
        id: id,
        status: "running",
        mode: execution["mode"],
        request: %{},
        execution: execution,
        target_kind: "composition_version",
        target_ref: to_string(version.version)
      })

    with {:ok, run} <- Store.record_run(attrs) do
      Atelier.Stream.emit(
        stream,
        :started,
        %{"composition_version_id" => version.id, "mode" => execution["mode"]},
        run_id: run.id
      )

      {:ok, run}
    end
  end

  @doc """
  The nodes that could run right now.

  A node is ready when every node with an edge into it has **settled** —
  completed or been skipped — at least one edge into it was taken, it has not
  settled itself, nothing holds its claim, and its gate has been approved if it
  has one. Zero, one, or several: a chain's ready set is never more than one,
  which is why hand-written chain loops read the same as they did.

  "At least one edge taken" is what makes routing work. An edge carries a
  condition, the condition is read against the run's shared state, and a node
  every edge into which was *not* taken is skipped rather than left waiting.
  """
  @spec ready(Run.t()) :: [map()]
  def ready(%Run{} = run) do
    topology = topology(run)
    execution = run.execution || %{}
    completed = execution["completed"] || %{}
    skipped = execution["skipped"] || %{}
    approved = execution["approved"] || []
    state = execution["state"] || %{}
    claimed = claimed_node_ids(run)

    Enum.filter(Topology.nodes(topology), fn node ->
      id = node["id"]

      not settled?(id, completed, skipped) and
        id not in claimed and
        predecessors_settled?(topology, id, completed, skipped) and
        entered?(topology, id, completed, state) and
        gate_open?(node, approved)
    end)
  end

  @doc """
  The nodes this run will never reach, with why.

  A skip is a result, not an absence: "the escalation branch did not run" is
  something a person reading a trace should be told, and something a case can
  assert. Keyed by node id, valued by the reason.
  """
  @spec skipped(Run.t()) :: %{String.t() => String.t()}
  def skipped(%Run{} = run), do: (run.execution || %{})["skipped"] || %{}

  @doc "Run every node that is ready, at once. See the moduledoc on concurrency."
  @spec advance(Run.t(), keyword()) :: outcome()
  def advance(%Run{} = run, opts \\ []) do
    case ready(run) do
      [] -> finish(run)
      [node] -> advance(run, node, opts)
      nodes -> advance_many(run, nodes, opts)
    end
  end

  @doc "Run one named node, claiming it first."
  @spec advance(Run.t(), map(), keyword()) :: outcome()
  def advance(%Run{} = run, node, opts) when is_map(node) do
    case claim(run, node) do
      {:error, reason} ->
        fail(run, node, nil, describe(reason))

      {:ok, claim_run} ->
        notify(:started, run, node, %{run: claim_run})

        case execute(run, node, claim_run, opts) do
          {:ok, produced} -> apply_result(run, node, claim_run, produced)
          {:repair_from, target, reason} -> rewind(run, node, claim_run, target, reason)
          {:error, reason} -> fail(run, node, claim_run, reason)
        end

      :taken ->
        # Somebody else has it. Not an error: the other driver will record it,
        # and the caller's next `ready/1` will reflect that.
        {:advanced, fresh!(run)}
    end
  end

  @doc "Approve one gated node. Approval is per node, never for the run."
  @spec approve(Run.t(), map() | String.t(), term()) :: {:ok, Run.t()} | {:error, term()}
  def approve(%Run{} = run, node_or_id, actor) do
    id = if is_map(node_or_id), do: node_or_id["id"], else: node_or_id

    mutate(run, fn current ->
      execution = current.execution || %{}
      approved = Enum.uniq([id | execution["approved"] || []])

      execution =
        execution
        |> Map.put("approved", approved)
        |> Map.put("approved_by", Map.put(execution["approved_by"] || %{}, id, actor_id(actor)))

      %{execution: execution, status: "running"}
    end)
  rescue
    error in Store.Error -> {:error, error.reason}
  end

  @doc "Run to the end, or to the first gate that is not open."
  @spec run(map(), map(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def run(version, input, opts \\ []) do
    with {:ok, run} <- start(version, input, opts), do: do_drive(run, opts)
  rescue
    error in Store.Error -> {:error, error.reason}
  end

  @doc """
  Drive a run that already exists to its end, or to its first closed gate.

  `run/3` starts one and drives it; this is the second half on its own, which is
  what a retry needs — `retry/1` clears the failure and then somebody has to
  carry on, and until now the only loop that could was private.
  """
  @spec drive(Run.t(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def drive(%Run{} = run, opts \\ []) do
    do_drive(run, opts)
  rescue
    error in Store.Error -> {:error, error.reason}
  end

  @doc """
  Clear a failure so the failed node can be tried again.

  The failed node run stays: it is what happened, and a retry that erased the
  attempt before it would make the record a lie.
  """
  @spec retry(Run.t()) :: Run.t()
  def retry(%Run{status: "error"} = run) do
    {:ok, run} = mutate(run, fn _current -> %{status: "running", error: nil} end)
    run
  end

  def retry(%Run{} = run), do: run

  @doc """
  The node whose gate is holding this run, or nil.

  `drive/2` and `run/3` answer `{:ok, run}` for a gated run as well as a finished
  one, because both are "it stopped where it was supposed to". A caller that then
  wants to open the gate needs to know which node to approve, and approving is
  per node — so asking is this.
  """
  @spec gated_node(Run.t()) :: map() | nil
  def gated_node(%Run{} = run) do
    topology = topology(run)
    execution = run.execution || %{}
    completed = execution["completed"] || %{}
    skipped = execution["skipped"] || %{}
    state = execution["state"] || %{}

    Enum.find(Topology.nodes(topology), fn node ->
      id = node["id"]

      not settled?(id, completed, skipped) and
        not gate_open?(node, execution["approved"] || []) and
        predecessors_settled?(topology, id, completed, skipped) and
        entered?(topology, id, completed, state)
    end)
  end

  @doc "Every node run of a composition run, in the order they were recorded."
  @spec node_runs(Run.t()) :: [Run.t()]
  def node_runs(%Run{id: id}), do: ok!(Store.node_runs(id), "read the node runs")

  ## The loop ------------------------------------------------------------------

  defp do_drive(run, opts) do
    case advance(run, opts) do
      {:advanced, next} -> do_drive(next, opts)
      {:done, finished} -> {:ok, finished}
      {:gated, gated, _node} -> {:ok, gated}
      {:failed, failed, _node, _reason} -> {:ok, failed}
    end
  end

  # A fan-out. The nodes run at once; the merge is single-threaded, because two
  # nodes writing disjoint keys would still race on the map.
  defp advance_many(run, nodes, opts) do
    max = run.execution["max_concurrency"] || Keyword.get(opts, :max_concurrency) || length(nodes)
    owner = self()

    results =
      nodes
      |> Task.async_stream(
        fn node ->
          Store.allow(owner, self())

          case claim(run, node) do
            {:ok, claim_run} ->
              notify(:started, run, node, %{run: claim_run})
              {node, claim_run, execute(run, node, claim_run, opts)}

            :taken ->
              {node, nil, :taken}

            {:error, reason} ->
              {node, nil, {:error, describe(reason)}}
          end
        end,
        max_concurrency: max,
        ordered: true,
        timeout: Keyword.get(opts, :timeout, :infinity)
      )
      |> Enum.map(fn {:ok, result} -> result end)

    Enum.reduce_while(results, {:advanced, fresh!(run)}, fn
      {_node, _claim, :taken}, acc ->
        {:cont, acc}

      {node, claim_run, {:ok, produced}}, {_, acc_run} ->
        case apply_result(acc_run, node, claim_run, produced) do
          {:advanced, next} -> {:cont, {:advanced, next}}
          other -> {:halt, other}
        end

      {node, claim_run, {:repair_from, target, reason}}, {_, acc_run} ->
        {:halt, rewind(acc_run, node, claim_run, target, reason)}

      {node, claim_run, {:error, reason}}, {_, acc_run} ->
        {:halt, fail(acc_run, node, claim_run, reason)}
    end)
  end

  ## Claiming ------------------------------------------------------------------

  # The store does the claiming, on the side that has the database: it reads the
  # stored run (a driver holding a stale copy would happily run a node somebody
  # else finished), numbers the visit from the attempts that have *settled*,
  # names the predecessor runs, and inserts against the unique index on
  # `(parent_run_id, node_id, iteration)`. Exactly one claimant wins; the rest
  # are told `:taken`. A `seq` collision between two claims of one fan-out is
  # retried there too — it says nothing about this node, and it used to drop the
  # node from the run silently.
  defp claim(run, node) do
    Store.claim_node(run, %{
      node_id: node["id"],
      label: node["label"],
      predecessors: Topology.predecessors(topology(run), node["id"]),
      mode: run.execution["mode"]
    })
  end

  defp claimed_node_ids(run) do
    run
    |> node_runs()
    |> Enum.filter(&(&1.status == "running"))
    |> Enum.map(& &1.node_id)
  end

  ## Executing one node --------------------------------------------------------

  # Passed straight through, `{:repair_from, _, _}` included: what to do about a
  # node that asked for an upstream repair is `advance/3`'s decision, because it
  # changes the run rather than the node.
  defp execute(run, node, claim_run, opts) do
    inputs = State.read(run.execution["state"] || %{}, node)

    Atelier.Engine.Node.run(run, node, claim_run, inputs, opts)
  end

  defp apply_result(run, node, claim_run, produced) do
    id = node["id"]
    iteration = claim_run.iteration

    # Merged into the run as stored when the write lands, not as this driver
    # last saw it: a second driver's node may have completed in between, and its
    # keys are in the state this one has not read.
    merged =
      mutate(run, fn current ->
        case State.merge((current.execution || %{})["state"] || %{}, node, produced) do
          {:ok, state} ->
            execution =
              current.execution
              |> Map.put("state", state)
              |> put_in_map("completed", id, iteration)
              |> put_in_map("iterations", id, iteration)
              |> Map.update("log", [], &(&1 ++ [%{"node" => id, "iteration" => iteration}]))

            %{execution: execution}

          {:error, reason} ->
            {:abort, reason}
        end
      end)

    case merged do
      {:ok, run} ->
        # Re-read before closing it. The struct the engine has held since
        # `claim/2` predates the node actually running: `Runs.run/4` records the
        # request, the response and the execution *into that row*, and the
        # in-memory copy knows none of it. A host handed the stale one saw an
        # empty execution and so could not see what a node's tools had said —
        # which is exactly what `on_node(:completed, ...)` is for.
        claim_run = close_claim(claim_run, %{status: "completed"})

        notify(:completed, run, node, %{
          run: claim_run,
          output: output_of(node, produced),
          produced: produced
        })

        # A completion can settle a branch: the node that just ran decided which
        # way the run goes, and the roads not taken are answered now rather than
        # waited on.
        run = skip_unreachable(run)

        case ready(run) do
          [] -> finish(run)
          _ -> {:advanced, run}
        end

      {:error, {:abort, reason}} ->
        fail(run, node, claim_run, reason)
    end
  end

  @doc """
  Un-complete a node and everything downstream of it, so the run goes again from
  there.

  For a check the failing node cannot fix. `tofu plan` failing says the Terraform
  is wrong, and the node that writes Terraform ran three nodes ago — repairing
  the plan node would ask it to fix something it did not write. The chain runner
  had this and the engine did not, which is why the one host running a real
  composition could not move to it.

  What it does, and deliberately no more: the named node and every node it
  reaches lose their `completed` mark, so `ready/1` offers the named node again.
  The node *runs* stay — they are what happened, and a rewind that erased them
  would make the record a lie, the same reason `retry/1` keeps a failed attempt.
  The reason is written into state under `repair`, so the node that goes again is
  told what was wrong with what it produced.

  An approval already given is not revoked: somebody said yes to that node, and
  a downstream failure is not them changing their mind.
  """
  @spec rewind(Run.t(), String.t(), String.t()) :: {:ok, Run.t()} | {:error, term()}
  def rewind(%Run{} = run, target, reason) do
    topology = topology(run)

    case resolve_node(topology, target) do
      nil ->
        {:error, "no node #{inspect(target)} to repair from"}

      %{"id" => id} ->
        affected =
          topology
          |> Topology.nodes()
          |> Enum.map(& &1["id"])
          |> Enum.filter(&(&1 == id or Topology.reaches?(topology, id, &1)))

        mutate(run, fn current ->
          execution =
            (current.execution || %{})
            |> Map.update("completed", %{}, &Map.drop(&1, affected))
            |> Map.update("skipped", %{}, &Map.drop(&1, affected))
            |> Map.update("state", %{}, &Map.put(&1, "repair", to_string_reason(reason)))
            |> then(fn execution ->
              repairs = execution["repairs"] || %{}
              Map.put(execution, "repairs", Map.update(repairs, id, 1, &(&1 + 1)))
            end)

          %{execution: execution, status: "running", error: nil}
        end)
    end
  rescue
    error in Store.Error -> {:error, error.reason}
  end

  # A node is named by id in a topology and by label in the authored form a
  # person wrote, and `repair: %{from: ...}` is written by a person.
  defp resolve_node(topology, target) do
    nodes = Topology.nodes(topology)

    Enum.find(nodes, &(&1["id"] == target)) || Enum.find(nodes, &(&1["label"] == target))
  end

  # The node asked; this is the engine doing it, and then reporting it as a
  # repair of the node that goes again rather than of the one that refused.
  defp rewind(run, node, claim_run, target, reason) do
    if claim_run, do: close_claim(claim_run, %{status: "error", error: to_string_reason(reason)})

    case rewind(run, target, reason) do
      {:ok, rewound} ->
        topology = topology(rewound)
        target_node = resolve_node(topology, target)
        attempt = get_in(rewound.execution, ["repairs", target_node["id"]]) || 1

        if attempt > repair_max(node) do
          fail(rewound, node, nil, reason)
        else
          notify(:repairing, rewound, target_node, %{
            attempt: attempt,
            reason: reason,
            asked_by: node["id"]
          })

          {:advanced, rewound}
        end

      {:error, why} ->
        fail(run, node, nil, why)
    end
  end

  defp repair_max(%{"repair" => %{"max" => max}}) when is_integer(max), do: max
  defp repair_max(%{"repair" => %{max: max}}) when is_integer(max), do: max
  defp repair_max(_node), do: 0

  defp fail(run, node, claim_run, reason) do
    claim_run =
      if claim_run do
        # Re-read for the same reason `apply_result/4` does: whatever the node got
        # as far as is on the row, not on the copy taken before it ran.
        close_claim(claim_run, %{status: "error", error: to_string_reason(reason)})
      end

    error = "#{node["label"] || node["id"]}: #{to_string_reason(reason)}"
    {:ok, failed} = mutate(run, fn _current -> %{status: "error", error: error} end)

    notify(:failed, failed, node, %{run: claim_run, reason: reason})

    stream_of(failed)
    |> Atelier.Stream.emit(
      :error,
      %{"message" => "#{node["label"] || node["id"]}: #{to_string_reason(reason)}"},
      run_id: failed.id
    )

    {:failed, failed, node, reason}
  end

  # What a node produced, as the thing a host would call its output: the value
  # for a node that writes one key, the whole map for a node that writes several.
  defp output_of(node, produced) do
    case List.wrap(node["writes"]) do
      [key] -> Map.get(produced, key)
      _ -> produced
    end
  end

  defp finish(run) do
    gated = gated_node(run)

    if gated do
      {:ok, run} = mutate(run, fn _current -> %{status: "gated"} end)
      notify(:gated, run, gated, %{})
      Atelier.Stream.emit(stream_of(run), :done, %{"status" => "gated"}, run_id: run.id)
      {:gated, run, gated}
    else
      {:ok, run} = mutate(run, fn _current -> %{status: "completed"} end)
      Atelier.Stream.emit(stream_of(run), :done, %{"status" => "completed"}, run_id: run.id)
      {:done, run}
    end
  end

  ## Readiness ----------------------------------------------------------------

  defp settled?(id, completed, skipped),
    do: Map.has_key?(completed, id) or Map.has_key?(skipped, id)

  defp predecessors_settled?(topology, id, completed, skipped) do
    topology
    |> Topology.predecessors(id)
    |> Enum.all?(&settled?(&1, completed, skipped))
  end

  # An entry node is entered by definition: there is no edge for anything to
  # have taken. Everything else needs one edge into it that was taken, which for
  # a topology with no conditions on it is every edge.
  defp entered?(topology, id, completed, state) do
    case Topology.edges_into(topology, id) do
      [] -> true
      edges -> Enum.any?(edges, &taken?(topology, &1, completed, state))
    end
  end

  # An edge is taken when the node it comes from completed and its condition
  # held — and, for an `otherwise` edge, when no sibling out of that node did.
  defp taken?(topology, edge, completed, state) do
    Map.has_key?(completed, edge["from"]) and
      edge in Condition.taken(Topology.edges_out_of(topology, edge["from"]), state)
  end

  # Every node that can no longer be reached, to a fixed point: a branch nobody
  # took settles, and so does everything downstream of it. Without this a router
  # would leave the road not taken pending forever, and the run would report
  # completed with half its nodes in no state at all.
  defp skip_unreachable(run) do
    topology = topology(run)

    {:ok, run} =
      mutate(run, fn current ->
        execution = current.execution || %{}
        already = execution["skipped"] || %{}
        state = execution["state"] || %{}

        case newly_skipped(topology, execution["completed"] || %{}, already, state) do
          ^already -> :noop
          skipped -> %{execution: Map.put(execution, "skipped", skipped)}
        end
      end)

    run
  end

  defp newly_skipped(topology, completed, skipped, state) do
    Enum.reduce(Topology.nodes(topology), skipped, fn node, acc ->
      id = node["id"]

      cond do
        Map.has_key?(completed, id) or Map.has_key?(acc, id) ->
          acc

        not predecessors_settled?(topology, id, completed, acc) ->
          acc

        entered?(topology, id, completed, state) ->
          acc

        true ->
          Map.put(acc, id, skip_reason(topology, id, acc))
      end
    end)
    |> then(fn acc ->
      # One pass settles a node whose predecessors were already settled; a
      # branch several nodes long needs one pass per node, so repeat until
      # nothing changes.
      if acc == skipped, do: acc, else: newly_skipped(topology, completed, acc, state)
    end)
  end

  defp skip_reason(topology, id, skipped) do
    if Enum.any?(Topology.predecessors(topology, id), &Map.has_key?(skipped, &1)),
      do: "a node before it was skipped",
      else: "no branch into it was taken"
  end

  ## Helpers -------------------------------------------------------------------

  # A gate holds its own node. Approving one never opens another, which is the
  # difference from the chain runner it replaces.
  defp gate_open?(node, approved), do: node["gate"] != "approval" or node["id"] in approved

  defp topology(run) do
    version_id = run.execution["composition_version_id"]
    ok!(Store.composition_version(version_id), "read composition version #{version_id}").topology
  end

  defp put_in_map(execution, key, id, value),
    do: Map.update(execution, key, %{id => value}, &Map.put(&1, id, value))

  # The host hears about a node through `Atelier.Engine.Host`, and a stream —
  # when the run has one — through a `node` event; the same moments, both ways.
  defp notify(event, run, node, payload) do
    Host.on_node(event, run, node, payload)
    stream_node(run, node, event, payload)
  end

  @doc false
  # A node changed, onto the run's stream. `Atelier.Engine.Node` calls this for
  # a repair inside one visit, which the engine does not see.
  def stream_node(run, node, event, payload \\ %{}) do
    claim = payload[:run]

    Atelier.Stream.emit(
      stream_of(run),
      :node,
      %{"event" => Atom.to_string(event), "label" => node["label"] || node["id"]},
      run_id: run.id,
      node_id: node["id"],
      iteration: claim && claim.iteration
    )
  end

  @doc false
  def stream_of(%Run{execution: execution}), do: (execution || %{})["stream"]

  # How many times a write may lose to another driver before this one gives up.
  # Each loss means somebody else changed the run in the moment between this
  # driver reading it and writing it — rare once, and a sign of something
  # pathological many times over.
  @stale_retries 10

  # Change a run through the store: `fun` is handed the run and answers the
  # attributes to write, `:noop`, or `{:abort, reason}`. When the write loses to
  # another driver's (`{:error, :stale}`), the run is read again and `fun` is
  # asked again — so a change is always made to what is stored, never to what
  # this driver happened to read earlier.
  defp mutate(run, fun, attempts \\ @stale_retries) do
    case fun.(run) do
      :noop ->
        {:ok, run}

      {:abort, reason} ->
        {:error, {:abort, reason}}

      attrs ->
        case Store.update_run(run, attrs) do
          {:ok, updated} ->
            {:ok, updated}

          {:error, :stale} when attempts > 0 ->
            mutate(fresh!(run), fun, attempts - 1)

          {:error, reason} ->
            raise Store.Error, operation: "update run #{run.id}", reason: reason
        end
    end
  end

  # A node's own row, closed. Re-read first: `Runs.run/4` recorded the node's
  # request and response into it after this driver's copy was taken.
  defp close_claim(claim_run, attrs) do
    {:ok, closed} = mutate(fresh!(claim_run), fn _current -> attrs end)
    closed
  end

  defp fresh!(run), do: ok!(Store.get_run(run.id), "read run #{run.id}")

  defp ok!({:ok, value}, _operation), do: value

  defp ok!({:error, reason}, operation),
    do: raise(Store.Error, operation: operation, reason: reason)

  defp describe(%Ecto.Changeset{} = changeset), do: Atelier.Errors.sentence(changeset)
  defp describe(reason), do: to_string_reason(reason)

  defp actor_id(%{id: id}), do: id
  defp actor_id(actor) when is_binary(actor), do: actor
  defp actor_id(_), do: nil

  defp to_string_reason(reason) when is_binary(reason), do: reason
  defp to_string_reason(reason), do: inspect(reason)
end
