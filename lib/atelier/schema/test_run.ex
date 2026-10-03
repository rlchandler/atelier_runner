defmodule Atelier.Schema.TestRun do
  @moduledoc """
  One execution of a suite against one definition.

  `required_failed` is separate from `failed` on purpose: it is the number the
  publish gate reads, and burying it inside a total would mean a gate that has to
  re-derive its own condition from a list.

  `selection` is which cases ran and `partial` is whether that was fewer than
  the suite. A partial run is useful while iterating and useless as evidence: a
  green run of the two cases somebody picked says nothing about the rest, so
  `publishable?/1` is false for one however it went.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "atelier_test_runs" do
    field(:subject, :string, default: "agent")
    field(:agent_id, :binary_id)
    field(:tool_name, :string)
    field(:composition_id, :binary_id)

    field(:agent_version_id, :binary_id)
    field(:definition_hash, :string)
    field(:suite_revision_id, :binary_id)
    field(:target_kind, :string)
    field(:target_ref, :string)

    field(:selection, {:array, :binary_id}, default: [])
    field(:partial, :boolean, default: false)

    field(:started_at, :utc_datetime_usec)
    field(:finished_at, :utc_datetime_usec)

    field(:total, :integer, default: 0)
    field(:passed, :integer, default: 0)
    field(:failed, :integer, default: 0)
    field(:skipped, :integer, default: 0)
    field(:required_failed, :integer, default: 0)

    # The runner key this test run arrived under, when a runner ran it.
    field(:runner, :string)

    timestamps()
  end

  @doc false
  def changeset(run, attrs) do
    run
    |> cast(attrs, [
      :subject,
      :agent_id,
      :tool_name,
      :composition_id,
      :agent_version_id,
      :definition_hash,
      :suite_revision_id,
      :target_kind,
      :target_ref,
      :selection,
      :partial,
      :started_at,
      :finished_at,
      :total,
      :passed,
      :failed,
      :skipped,
      :required_failed,
      :runner
    ])

    # No `agent_id` requirement: a run of tool cases belongs to no agent, because
    # a tool is shared by several.
  end

  @doc "Whether this result permits a publish. Never, for a partial run."
  @spec publishable?(t()) :: boolean()
  def publishable?(%__MODULE__{partial: true}), do: false
  def publishable?(%__MODULE__{required_failed: 0}), do: true
  def publishable?(%__MODULE__{}), do: false

  @doc "What this suite run was about."
  @spec subject(t()) :: Atelier.Subject.t() | nil
  def subject(%__MODULE__{} = run), do: Atelier.Subject.of(run)

  @type t :: %__MODULE__{}
end
