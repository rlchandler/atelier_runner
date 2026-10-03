defmodule Atelier.Schema.Composition do
  @moduledoc """
  A named arrangement of agents, versioned as one thing.

  What a chain was, generalised. The `pattern` says which shapes are legal and
  which editor a person gets; the topology on each version says what the
  arrangement actually is. A chain is the pattern whose topologies are lines.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "atelier_compositions" do
    field(:key, :string)
    field(:name, :string)
    field(:description, :string)
    field(:pattern, :string, default: "chain")
    field(:active_version_id, :binary_id)
    field(:draft_version_id, :binary_id)
    field(:archived_at, :utc_datetime_usec)

    has_many(:versions, Atelier.Schema.CompositionVersion, foreign_key: :composition_id)

    timestamps()
  end

  @type t :: %__MODULE__{}

  @fields ~w(key name description pattern active_version_id draft_version_id archived_at)a

  @doc false
  def changeset(composition, attrs) do
    composition
    |> cast(attrs, @fields)
    |> validate_required([:key, :pattern])
    |> validate_format(:key, ~r/^[a-z0-9_:-]+$/,
      message: "may contain lower-case letters, digits, underscores, colons and hyphens"
    )
    |> unique_constraint(:key)
  end
end
