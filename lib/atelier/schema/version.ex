defmodule Atelier.Schema.Version do
  @moduledoc """
  One immutable snapshot of what an agent was.

  Append-only, without exception. Nothing updates a published version in place —
  not a typo fix, not a "small" prompt tweak — because the whole value of a
  version is that it still says what it said when someone approved it.

  `content_hash` is `Atelier.Definition.content_hash/1` over the stored
  definition. It is what lets an approval bind to content rather than to a row
  id, what makes cross-environment drift visible without transferring anything,
  and what keeps an unchanged export from churning in git.

  `origin` records where the definition came from — authored here, adopted from
  code, or transferred from another environment — with the provenance columns
  filled in for the transferred case.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @statuses ~w(draft proposed published retired)
  # `migration`: written by `Atelier.Migration.update_definitions/2`, a change
  # every environment makes the same way, reviewed as the commit that carries it.
  @origins ~w(authored adopted transferred imported migration)

  schema "atelier_agent_versions" do
    field(:agent_id, :binary_id)
    field(:version, :integer)
    field(:status, :string, default: "draft")

    field(:definition, :map, default: %{})
    field(:content_hash, :string)
    field(:format_version, :integer)

    field(:changelog, :string)
    field(:parent_version_id, :binary_id)

    field(:origin, :string, default: "authored")
    field(:source_environment, :string)
    field(:source_version, :integer)
    field(:source_hash, :string)
    field(:transferred_at, :utc_datetime_usec)

    field(:published_at, :utc_datetime_usec)
    field(:published_by, :string)
    field(:approved_by, :string)

    timestamps()
  end

  @castable [
    :agent_id,
    :version,
    :status,
    :definition,
    :content_hash,
    :format_version,
    :changelog,
    :parent_version_id,
    :origin,
    :source_environment,
    :source_version,
    :source_hash,
    :transferred_at,
    :published_at,
    :published_by,
    :approved_by
  ]

  @doc false
  def changeset(version, attrs) do
    version
    |> cast(attrs, @castable)
    |> validate_required([:agent_id, :version, :status, :definition, :content_hash])
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:origin, @origins)
    |> unique_constraint([:agent_id, :version])
  end

  def statuses, do: @statuses
  def origins, do: @origins

  @type t :: %__MODULE__{}
end
