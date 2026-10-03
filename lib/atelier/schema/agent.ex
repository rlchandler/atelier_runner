defmodule Atelier.Schema.Agent do
  @moduledoc """
  One manageable agent.

  Thin on purpose: everything that describes what the agent *does* lives in its
  versions, because that is the thing that changes and has to be kept. This row
  is identity and pointers.

  `key` is the host's own identifier for the agent — whatever it passes when it
  asks the resolver for a definition. The library never invents it.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "atelier_agents" do
    field(:key, :string)
    field(:name, :string)
    field(:description, :string)

    # How this agent got here: `"authored"` for one written in the builder,
    # `"imported"` for one a bundle brought in — a migration's initial import,
    # or a restore. Two values, because there are now two ways in. The library
    # does not dispatch on it.
    #
    # It reads alongside `Atelier.Schema.Version`'s `origin`, which answers the
    # same question about one version: this says how the agent first arrived,
    # that says how a given version of it did.
    field(:origin, :string)

    field(:active_version_id, :binary_id)
    field(:draft_version_id, :binary_id)

    # Who is editing, and since when. Not a lock — there is no way to stop
    # someone taking over, and a lock nobody can clear is worse than a collision
    # you can see. This makes the collision visible.
    field(:draft_held_by, :string)
    field(:draft_held_at, :utc_datetime_usec)

    field(:archived_at, :utc_datetime_usec)

    has_many(:versions, Atelier.Schema.Version, foreign_key: :agent_id)

    timestamps()
  end

  @castable [
    :key,
    :name,
    :description,
    :origin,
    :active_version_id,
    :draft_version_id,
    :draft_held_by,
    :draft_held_at,
    :archived_at
  ]

  @doc false
  def changeset(agent, attrs) do
    agent
    |> cast(attrs, @castable)
    |> validate_required([:key])
    |> unique_constraint(:key)
  end

  @type t :: %__MODULE__{}
end
