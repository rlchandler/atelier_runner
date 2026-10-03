defmodule Atelier.Schema.CompositionVersion do
  @moduledoc """
  One frozen arrangement: which agents, related how, at which versions.

  The topology is validated here rather than when a run reaches a bad node —
  an edge naming a node that does not exist, two concurrent nodes claiming one
  write key, a node reading something nothing upstream produces. All three are
  decidable from the topology alone, so a version that has any of them is
  never created.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Atelier.Compositions.Topology

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @statuses ~w(draft proposed published)

  schema "atelier_composition_versions" do
    field(:composition_id, :binary_id)
    field(:version, :integer)
    field(:status, :string, default: "draft")
    field(:pattern, :string, default: "chain")
    field(:topology, :map, default: %{})
    field(:supplied, {:array, :string}, default: [])
    field(:content_hash, :string)
    field(:changelog, :string)
    field(:published_at, :utc_datetime_usec)
    field(:published_by, :string)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @fields ~w(composition_id version status pattern topology supplied content_hash changelog
             published_at published_by)a

  @doc "The statuses a version can have."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc false
  def changeset(version, attrs) do
    version
    |> cast(attrs, @fields)
    |> validate_required([:composition_id, :version, :pattern, :topology, :content_hash])
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint([:composition_id, :version])
    |> validate_topology()
  end

  # The version's own `supplied` is what the topology is checked against, so a
  # version created later — a re-pin, a draft off a published one — is held to
  # the same contract rather than to an empty one it would always fail.
  defp validate_topology(changeset) do
    supplied = get_field(changeset, :supplied) || []

    case get_field(changeset, :topology) do
      topology when is_map(topology) ->
        case Topology.problems(topology, supplied) do
          [] -> changeset
          problems -> add_error(changeset, :topology, Enum.join(problems, "; "))
        end

      _other ->
        add_error(changeset, :topology, "must be a map of nodes and edges")
    end
  end
end
