defmodule Atelier.Schema.Run do
  @moduledoc """
  One execution of one definition against one input.

  **Append-only.** Editing a completed run forks a child (`parent_run_id`);
  re-running an unchanged definition appends a sibling. Nothing is overwritten,
  so the history is the table — including the branches that were tried and
  rejected, which are usually the most useful part of it.

  `definition_hash` is frozen onto the row rather than read through
  `version_id`, so a run stays readable and comparable after the version it came
  from has been superseded or retired.

  A run is about a **subject** — an agent, a tool, or a chain — and records its
  **target**: the draft, the version, the unsaved working copy, the tool
  contract it ran against — or `captured`, for what production did, recorded
  from a trace so later runs have something to be read against. "What did this run" is the first thing a reader
  asks, and a content hash alone does not answer it.

  Ratings and notes are the only mutable fields, and they are review, not result.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  # `interrupted` is an agent that stopped at a tool somebody has to approve;
  # `gated` is a chain run parked at its approval step.
  @statuses ~w(pending running completed error interrupted gated)

  @target_kinds ~w(draft version working contract chain_version composition_version captured)

  schema "atelier_runs" do
    field(:subject, :string, default: "agent")
    field(:agent_id, :binary_id)
    field(:tool_name, :string)
    field(:composition_id, :binary_id)

    # Where this run sits in a composition's graph. `node_id` is the node in
    # the version's topology, `iteration` counts visits to it (a loop reaches
    # one node more than once), and `predecessor_run_ids` names every run this
    # one waited for — which `parent_run_id` cannot, because a join node has
    # more than one.
    field(:node_id, :string)
    field(:iteration, :integer)
    field(:predecessor_run_ids, {:array, :binary_id}, default: [])

    field(:version_id, :binary_id)
    field(:target_kind, :string)
    field(:target_ref, :string)
    field(:definition_hash, :string)
    field(:fixture_id, :binary_id)

    field(:seq, :integer)
    field(:label, :string)
    field(:parent_run_id, :binary_id)

    field(:request, :map, default: %{})
    field(:response, :map)
    field(:execution, :map)
    field(:mode, :string, default: "replay")

    field(:status, :string, default: "pending")
    field(:error, :string)
    field(:latency_ms, :integer)
    field(:token_usage, :map, default: %{})
    field(:estimated_cost, :float)

    field(:rating, :integer)
    field(:notes, :string)

    # Bumped on every write the engine makes, so two drivers on one run cannot
    # silently overwrite each other's `execution` — see `Atelier.Store`.
    field(:lock_version, :integer, default: 1)

    # The runner key a run arrived under, when it arrived through the runner
    # API; nil for a run written in-process.
    field(:runner, :string)

    timestamps()
  end

  @castable [
    :subject,
    :agent_id,
    :tool_name,
    :composition_id,
    :node_id,
    :iteration,
    :predecessor_run_ids,
    :version_id,
    :target_kind,
    :target_ref,
    :definition_hash,
    :fixture_id,
    :seq,
    :label,
    :parent_run_id,
    :request,
    :response,
    :execution,
    :mode,
    :status,
    :error,
    :latency_ms,
    :token_usage,
    :estimated_cost,
    :runner
  ]

  @doc false
  def changeset(run, attrs) do
    run
    |> cast(attrs, @castable)
    |> validate_required([:subject, :seq, :status, :request])
    |> validate_inclusion(:subject, Atelier.Subject.kinds())
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:target_kind, @target_kinds)
    |> validate_subject()
    |> unique_constraint([:agent_id, :seq])
    |> unique_constraint([:tool_name, :seq])
    |> unique_constraint([:composition_id, :seq])
    |> unique_constraint([:composition_id, :seq])
    # The engine's claim: one row per node per visit, so two callers racing for
    # a node resolve into one winner and one `:taken`.
    |> unique_constraint([:parent_run_id, :node_id, :iteration])
  end

  defp validate_subject(changeset) do
    case get_field(changeset, :subject) do
      "tool" -> validate_required(changeset, [:tool_name])
      "composition" -> validate_required(changeset, [:composition_id])
      _ -> validate_required(changeset, [:agent_id])
    end
  end

  @doc "The kinds of thing a run can be recorded against."
  @spec target_kinds() :: [String.t()]
  def target_kinds, do: @target_kinds

  @doc "What this run is about."
  @spec subject(t()) :: Atelier.Subject.t() | nil
  def subject(%__MODULE__{} = run), do: Atelier.Subject.of(run)

  @doc """
  Review-only changes.

  Deliberately separate from `changeset/2`, and deliberately unable to touch the
  request or the response: a review trail that can be edited into agreement with
  its conclusion is not a review trail.
  """
  def review_changeset(run, attrs) do
    run
    |> cast(attrs, [:rating, :notes, :label])
    |> validate_inclusion(:rating, 1..5)
  end

  @doc "The response's plain text, for comparison views."
  @spec response_text(t()) :: String.t()
  def response_text(%__MODULE__{response: %{"content" => content}}) when is_binary(content),
    do: content

  def response_text(_), do: ""

  def statuses, do: @statuses

  @type t :: %__MODULE__{}
end
