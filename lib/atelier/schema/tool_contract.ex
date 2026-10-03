defmodule Atelier.Schema.ToolContract do
  @moduledoc """
  The model-facing half of a tool, versioned.

  Changing what a tool claims to do changes agent behaviour as surely as
  changing a prompt does, so contracts version like everything else here.

  `status` is the honest part. A contract may be authored before anyone has
  written the Elixir behind it — that is contract-first authoring and it is
  supported. What is not supported is *publishing* an agent that names it, which
  is why the state is recorded rather than inferred: a contract that says
  `awaiting_implementation` is a promise nobody has kept yet, and it should read
  that way.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @statuses ~w(awaiting_implementation contract_unfulfilled ready retired)

  schema "atelier_tool_contracts" do
    field(:name, :string)
    field(:version, :integer, default: 1)
    field(:description, :string)
    # Authored: what the tool takes, readably. `input_schema` is derived from
    # this and stays the model-facing wire format.
    field(:inputs, {:array, :map}, default: [])
    field(:input_schema, :map, default: %{})

    # Authored: what it gives back. The half a contract used to leave unsaid.
    field(:output, :map)

    field(:status, :string, default: "awaiting_implementation")

    field(:side_effect_free, :boolean, default: false)

    # How this tool may be invoked safely, when it may be at all. A nil means
    # "never invoke", not "invoke freely" — the conservative reading is the only
    # safe default when the tool might be `run_opentofu`.
    field(:sandbox_mode, :map)

    field(:content_hash, :string)
    field(:changelog, :string)

    timestamps()
  end

  @castable [
    :name,
    :version,
    :description,
    :inputs,
    :output,
    :input_schema,
    :status,
    :side_effect_free,
    :sandbox_mode,
    :content_hash,
    :changelog
  ]

  @doc """
  What this contract says it takes, whichever way it was authored.

  `inputs` when they were authored, and otherwise recovered from `input_schema`
  — so a contract written before variables existed reads the same as one written
  after, and nothing had to be migrated to make it so. A schema too complex to
  express flatly yields `[]`, which is honest: the contract does take arguments,
  and this is not the format that can describe them.
  """
  @spec variables(t()) :: [Atelier.Tools.Variable.t()]
  def variables(%__MODULE__{inputs: inputs, input_schema: schema}) do
    case Atelier.Tools.Variable.normalise_all(inputs) do
      [] -> Atelier.Tools.Variable.from_schema(schema || %{})
      variables -> variables
    end
  end

  @doc false
  def changeset(contract, attrs) do
    contract
    |> cast(attrs, @castable)
    |> validate_required([:name, :version, :input_schema, :status])
    |> validate_inclusion(:status, @statuses)
    |> validate_format(:name, ~r/\A[a-z][a-z0-9_]*\z/,
      message: "must be lowercase with underscores, as the model will see it"
    )
    |> derive_input_schema()
    |> validate_schema()
    |> put_content_hash()
    |> unique_constraint([:name, :version])
  end

  # A schema the model cannot read is a tool the model cannot call, and the
  # failure would surface as an unexplained refusal rather than an error.
  # Only when there is something to derive from: a contract carrying a hand-written
  # schema and no variables keeps the schema it was given.
  defp derive_input_schema(changeset) do
    case get_field(changeset, :inputs) do
      inputs when is_list(inputs) and inputs != [] ->
        schema =
          inputs
          |> Atelier.Tools.Variable.normalise_all()
          |> Atelier.Tools.Variable.to_schema()

        put_change(changeset, :input_schema, schema)

      _ ->
        changeset
    end
  end

  defp validate_schema(changeset) do
    case get_field(changeset, :input_schema) do
      %{"type" => _} -> changeset
      %{} = empty when map_size(empty) == 0 -> changeset
      _ -> add_error(changeset, :input_schema, ~s(must be a JSON Schema object with a "type"))
    end
  end

  defp put_content_hash(changeset) do
    # `output` counts. Changing what a tool gives back changes agent behaviour as
    # surely as changing what it takes, and a hash that ignored it would report
    # two materially different contracts as the same one.
    contract = %{
      "name" => get_field(changeset, :name),
      "description" => get_field(changeset, :description),
      "input_schema" => get_field(changeset, :input_schema),
      "output" => get_field(changeset, :output)
    }

    put_change(changeset, :content_hash, Atelier.Definition.content_hash(contract))
  end

  @doc """
  The shape an MCP client expects from `tools/list`.

  A contract is name, description, and input schema, which is exactly MCP's
  shape — so this is a rename, not a translation.
  """
  @spec to_mcp(t()) :: map()
  def to_mcp(%__MODULE__{} = contract) do
    %{
      "name" => contract.name,
      "description" => contract.description || "",
      "inputSchema" => contract.input_schema
    }
  end

  def statuses, do: @statuses

  @type t :: %__MODULE__{}
end
