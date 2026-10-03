defmodule Atelier.Runner do
  @moduledoc """
  Running agents and compositions, with the database wherever it is.

  `atelier_runner` is the part of Atelier that runs things: it resolves a
  definition, runs it, drives a composition, runs a suite, and records what
  happened and what the agent did. It reads and writes through
  `Atelier.Store`, so the same code runs in two places:

    * **next to the database**, inside a host that has the whole library —
      `Atelier` delegates here, and nothing needs configuring;
    * **in a sandbox with no database** — a Fly sprite, a CI box — talking to
      the host's runner API over HTTP:

          # config/runtime.exs, in the sandbox
          config :atelier_runner,
            store:
              {Atelier.Store.HTTP,
               base_url: "https://myapp.internal/atelier/api/runner",
               key: System.fetch_env!("ATELIER_RUNNER_KEY")},
            runtime: Atelier.Runtime.Sagents,
            tools: [MyApp.Tools.WriteTerraformFile]

          # the sandbox's supervision tree
          children = [Atelier.Runner]

  What the sandbox has to bring itself: its tool implementations, its
  `Atelier.Engine.Host` and `Atelier.Engine.Driver` if it has them, and its
  provider credentials. See the README.

  ## What you can do here

    * `resolve/2` — the definition to build an agent from
    * `build_agent/2` — the agent itself, as your runtime builds it
    * `run/4` — run a definition against an input and record the run
    * `start_composition/3`, `advance_composition/2`, `drive_composition/2`,
      `run_composition/3`, `approve_node/3`, `retry_composition/1`,
      `rewind_composition/3` — compositions, by hand or to the end
    * `run_suite/3`, `run_tool_suite/1` — the regression suite
    * `get_run/1`, `node_runs/1`, `composition/1`, `composition_version/1`
  """

  alias Atelier.Engine
  alias Atelier.Resolver
  alias Atelier.Runs.Execution
  alias Atelier.Schema.CompositionVersion
  alias Atelier.Schema.Run
  alias Atelier.Store

  @doc "The runner's processes, for a host's supervision tree."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts \\ []), do: Atelier.Runner.Supervisor.child_spec(opts)

  @doc "The definition to build `agent_key` from. See `Atelier.Resolver.resolve/2`."
  defdelegate resolve(agent_key, opts \\ []), to: Resolver

  @doc """
  Build the agent your runtime builds for an agent key or a definition — the
  live version, resolved through the store, with its prompt filled from
  `:context` and its tools bound. See `Atelier.Runtime.build/2`.
  """
  defdelegate build_agent(definition_or_key, opts \\ []), to: Atelier.Runtime, as: :build

  @doc "Run a definition against a fixture or an input, and record the run."
  defdelegate run(subject_or_id, definition, fixture_or_input, opts \\ []), to: Execution

  @doc "One run, or nil."
  @spec get_run(String.t()) :: Run.t() | nil
  def get_run(id) do
    case Store.get_run(id) do
      {:ok, run} -> run
      {:error, _reason} -> nil
    end
  end

  @doc "A composition's live version, or nil."
  @spec composition(String.t()) :: CompositionVersion.t() | nil
  def composition(key) do
    case Store.active_composition_version(key) do
      {:ok, version} -> version
      {:error, _reason} -> nil
    end
  end

  @doc "One composition version, or nil."
  @spec composition_version(String.t()) :: CompositionVersion.t() | nil
  def composition_version(id) do
    case Store.composition_version(id) do
      {:ok, version} -> version
      {:error, _reason} -> nil
    end
  end

  @doc "Open a composition run without running anything yet."
  defdelegate start_composition(version, input, opts \\ []), to: Engine, as: :start

  @doc "The nodes of a composition run that could run right now."
  defdelegate ready_nodes(run), to: Engine, as: :ready

  @doc "Run a composition run's ready nodes. See `Atelier.Engine.advance/2`."
  defdelegate advance_composition(run, opts \\ []), to: Engine, as: :advance

  @doc "Record that `actor` approved one gated node."
  defdelegate approve_node(run, node, actor), to: Engine, as: :approve

  @doc "Run a composition to the end, or to the first gate that is not open."
  defdelegate run_composition(version, input, opts \\ []), to: Engine, as: :run

  @doc "Carry on a composition run that already exists."
  defdelegate drive_composition(run, opts \\ []), to: Engine, as: :drive

  @doc "Reopen a failed composition run so the next advance retries its node."
  defdelegate retry_composition(run), to: Engine, as: :retry

  @doc "Send a composition run back to an earlier node. See `Atelier.Engine.rewind/3`."
  defdelegate rewind_composition(run, target, reason), to: Engine, as: :rewind

  @doc "The node whose gate is holding a run, or nil."
  defdelegate gated_node(run), to: Engine

  @doc "A composition run's node runs, in the order they were recorded."
  defdelegate node_runs(run), to: Engine

  @doc "Run a subject's suite against a definition. See `Atelier.Tests.Runner`."
  defdelegate run_suite(subject, definition, opts \\ []), to: Atelier.Tests.Runner

  @doc "Run tool cases — every one, or one tool's."
  defdelegate run_tool_suite(opts \\ []), to: Atelier.Tests.Runner
end
