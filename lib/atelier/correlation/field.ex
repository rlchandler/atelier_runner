defmodule Atelier.Correlation.Field do
  @moduledoc """
  One declared correlation field, normalised.

  A host names the things it wants to correlate traces by — an account, a
  conversation, a background job — and this is what that declaration becomes once
  it has been validated. Everything downstream reads these structs rather than
  the raw keyword list, so there is one place where a malformed declaration is
  caught and one shape the migration, schema, query, and UI all agree on.

  Internal. The public API is `Atelier`.
  """

  @enforce_keys [:name, :field_type, :column_type, :label]
  defstruct [:name, :field_type, :column_type, :label, filter?: false, index: false]

  @typedoc """
  `index` is `false`, `true`, or a keyword list passed through to
  `Ecto.Migration.index/3` — which is how a partial index survives the round trip.
  """
  @type t :: %__MODULE__{
          name: atom(),
          field_type: atom(),
          column_type: atom(),
          label: String.t(),
          filter?: boolean(),
          index: boolean() | keyword()
        }
end
