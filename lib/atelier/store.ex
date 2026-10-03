defmodule Atelier.Store do
  @moduledoc """
  Everything running an agent needs from the database, as one behaviour.

  The engine, `Atelier.Runs`, the resolver, the trace Collector and the suite
  runner read and write through this and nothing else. Two implementations:

    * `Atelier.Store.Ecto` — the host's own database, in-process. What a host
      running agents next to its Repo uses, and the default.
    * `Atelier.Store.HTTP` — the runner API of an Atelier somewhere else. What a
      runner in a sandbox with no database uses (`atelier_runner`).

  The engine cannot tell which it has, which is the point: one conformance suite
  (`Atelier.Test.StoreConformance`) holds both to the same answers, and the
  runner API on the serving side is a thin coat over `Atelier.Store.Ecto`, so
  there is no second implementation of "claim a node" to drift from the first.

  ## Configuring it

      config :atelier, store: Atelier.Store.Ecto            # the default
      config :atelier_runner,
        store: {Atelier.Store.HTTP, base_url: "https://…/atelier/api/runner", key: "…"}

  ## The operations are coarse on purpose

  Anything that used to be *read, compute, write, and let the unique index catch
  the race* is one callback here, decided by the side that has the database:
  allocating a run's `seq`, claiming a composition node, labelling a sample.
  Over a network each of those would otherwise be several round trips with the
  race window open between them.

  ## Errors are values

  Every callback answers a tagged tuple. A network failure is
  `{:error, :unavailable}`, which the resolver answers with its last-known
  definition and the engine answers by leaving the run where it is.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Config
  alias Atelier.Definition

  defmodule Error do
    @moduledoc """
    A store answered with something the caller cannot carry on from — the far
    side unreachable, or a write it refused.

    Raised inside the engine and rescued at its edges (`Atelier.Engine.run/3`,
    `drive/2`), so a run whose store went away mid-step stops where it is and
    says why, rather than half-recording a node.
    """
    defexception [:operation, :reason]

    @impl true
    def message(%{operation: operation, reason: reason}),
      do: "the store could not #{operation}: #{inspect(reason)}"
  end

  alias Atelier.Schema.CompositionVersion
  alias Atelier.Schema.Fixture
  alias Atelier.Schema.Run
  alias Atelier.Schema.TestCase
  alias Atelier.Schema.TestResult
  alias Atelier.Schema.TestRun
  alias Atelier.Schema.ToolContract
  alias Atelier.Subject

  @typedoc "A failure: not there, a stale write, the far side unreachable, or something else."
  @type error :: {:error, :not_found | :stale | :unavailable | term()}

  @typedoc """
  A node about to be claimed: its id and label from the topology, and the ids of
  the nodes it waits on, so the claim can name the runs it followed.
  """
  @type claim :: %{
          required(:node_id) => String.t(),
          required(:label) => String.t() | nil,
          required(:predecessors) => [String.t()],
          required(:mode) => String.t() | nil
        }

  @typedoc """
  What a suite run needs, in one read: the cases, the fixtures they name, the
  suite revision they make up, and — for a caller with no definition of its own
  to test, like `mix atelier.test` — what is live.
  """
  @type manifest :: %{
          subject: Subject.t() | :tools,
          cases: [TestCase.t()],
          fixtures: %{String.t() => Fixture.t()},
          revision_id: String.t() | nil,
          live: Definition.t() | CompositionVersion.t() | ToolContract.t() | nil,
          live_version_id: String.t() | nil
        }

  @typedoc "One case's result, as the suite runner produced it."
  @type result :: %{
          required(:test_case_id) => String.t(),
          required(:outcome) => String.t(),
          optional(atom()) => term()
        }

  # Definitions -----------------------------------------------------------------

  @doc "The live definition of an agent."
  @callback live_definition(agent_key :: String.t()) :: {:ok, Definition.t()} | error()

  @doc "One published version of an agent's definition."
  @callback version_definition(agent_key :: String.t(), version :: pos_integer()) ::
              {:ok, Definition.t()} | error()

  @doc "The definition a composition's live version pins for one of its agents."
  @callback node_definition(composition_key :: String.t(), agent_key :: String.t()) ::
              {:ok, Definition.t()} | error()

  # Compositions ----------------------------------------------------------------

  @doc "One composition version, by id."
  @callback composition_version(id :: String.t()) :: {:ok, CompositionVersion.t()} | error()

  @doc "A composition's live version, by key."
  @callback active_composition_version(key :: String.t()) ::
              {:ok, CompositionVersion.t()} | error()

  # Runs ------------------------------------------------------------------------

  @doc "One run, by id."
  @callback get_run(id :: String.t()) :: {:ok, Run.t()} | error()

  @doc """
  Record a run: insert it, or update the row with its id when there is one.

  Idempotent on `attrs.id`, so a retried request records once. The store
  allocates `seq` for a new row and, when the caller gave none, the `label`
  ("run", or "sample N" for a repeat of an identical definition and input).
  """
  @callback record_run(attrs :: map()) :: {:ok, Run.t()} | error()

  @doc """
  Change a run the caller read earlier.

  `{:error, :stale}` when somebody else wrote it since — the caller reads it
  again and decides what its change means now.
  """
  @callback update_run(Run.t(), attrs :: map()) :: {:ok, Run.t()} | error()

  @doc """
  Claim one node of a composition run: one row per node per visit.

  `:taken` when another driver holds it or the stored run already completed it.
  The store reads the stored run, numbers the visit, names the predecessor runs
  and allocates `seq` — all on its own side, so two claimants cannot both win.
  """
  @callback claim_node(Run.t(), claim()) :: {:ok, Run.t()} | :taken | error()

  @doc "Every node run of a composition run, in the order they were recorded."
  @callback node_runs(run_id :: String.t()) :: {:ok, [Run.t()]} | error()

  # Inputs and the catalog -----------------------------------------------------

  @doc "One fixture, by id."
  @callback get_fixture(id :: String.t()) :: {:ok, Fixture.t()} | error()

  @doc "The current contract for each of `names` the catalog has. Missing names are omitted."
  @callback tool_contracts(names :: [String.t()]) :: {:ok, [ToolContract.t()]} | error()

  # Traces ----------------------------------------------------------------------

  @doc """
  Write a batch of captured events and roll them up onto their traces.

  Idempotent on `(trace_id, seq)`: an event already stored is skipped and not
  counted again, so a batch retried after a lost response cannot duplicate.
  Answers how many were newly written. The live screens are told by the side
  that wrote them.
  """
  @callback write_trace_events([map()]) :: {:ok, non_neg_integer()} | error()

  @doc "The next free `seq` for a trace, from what is stored."
  @callback next_trace_seq(trace_id :: String.t()) :: {:ok, non_neg_integer()} | error()

  @doc "Record that `count` events of a trace were shed under load."
  @callback record_trace_drops(trace_id :: String.t(), count :: pos_integer()) :: :ok | error()

  # Switches --------------------------------------------------------------------

  @doc "The observability switches overridden at runtime where the database is."
  @callback observability_overrides() :: {:ok, map()} | error()

  # Files -----------------------------------------------------------------------

  @doc """
  Keep a file a tool wrote, so the builder's screens can show it.

  `meta` carries `:trace_id`, `:run_id` and `:content_type` where known.
  Idempotent on `(trace_id, path, sha256)`.
  """
  @callback put_file(path :: String.t(), content :: binary(), meta :: map()) ::
              {:ok, map()} | error()

  # Suites ----------------------------------------------------------------------

  @doc "Every subject that has at least one case."
  @callback suite_subjects() :: {:ok, [Subject.t()]} | error()

  @doc """
  Everything a suite run reads, in one answer. `subject` is a subject, or
  `:tools` for every tool case in the catalog.
  """
  @callback suite_manifest(subject :: Subject.t() | :tools) :: {:ok, manifest()} | error()

  @doc """
  Record a finished suite run and its results, all or nothing.

  Idempotent on `attrs.id`.
  """
  @callback record_test_run(attrs :: map(), results :: [result()]) ::
              {:ok, TestRun.t(), [TestResult.t()]} | error()

  # Optional --------------------------------------------------------------------

  @doc """
  Whether this store is the database itself, in this BEAM.

  A local store is kept current by PubSub; a remote one by expiring what was
  read from it (`Atelier.Resolver`). Defaults to false.
  """
  @callback local?() :: boolean()

  @doc """
  Let a process the engine spawned use the caller's connection.

  For a store whose connections are per process — Ecto's sandbox — and a no-op
  for one that has none.
  """
  @callback allow(owner :: pid(), child :: pid()) :: :ok

  @optional_callbacks local?: 0, allow: 2

  # Dispatch --------------------------------------------------------------------

  @doc "The configured store module."
  @spec impl() :: module()
  def impl, do: Config.store()

  @doc "Whether the configured store is the database, in this BEAM."
  @spec local?() :: boolean()
  def local? do
    store = impl()
    Config.exports?(store, :local?, 0) and store.local?()
  end

  @doc "See `c:allow/2`."
  @spec allow(pid(), pid()) :: :ok
  def allow(owner, child) do
    store = impl()
    if Config.exports?(store, :allow, 2), do: store.allow(owner, child)
    :ok
  end

  for {name, arity} <- [
        live_definition: 1,
        version_definition: 2,
        node_definition: 2,
        composition_version: 1,
        active_composition_version: 1,
        get_run: 1,
        record_run: 1,
        update_run: 2,
        claim_node: 2,
        node_runs: 1,
        get_fixture: 1,
        tool_contracts: 1,
        write_trace_events: 1,
        next_trace_seq: 1,
        record_trace_drops: 2,
        observability_overrides: 0,
        put_file: 3,
        suite_subjects: 0,
        suite_manifest: 1,
        record_test_run: 2
      ] do
    args = Macro.generate_arguments(arity, __MODULE__)

    @doc "Calls `c:#{name}/#{arity}` on the configured store."
    def unquote(name)(unquote_splicing(args)), do: impl().unquote(name)(unquote_splicing(args))
  end
end
