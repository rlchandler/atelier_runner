defmodule Atelier.Schema.Fixture do
  @moduledoc """
  A named, reusable test input.

  A fixture is about a **subject** — an agent, a tool, or a chain
  (`Atelier.Subject`). For an agent or a chain, `input` holds the messages to
  send and the context variable values to fill; for a tool it holds the
  `arguments` the tool is called with. `source` records where it came from, and that is not
  bookkeeping: a fixture seeded from a real conversation inherits that
  conversation's privacy and retention obligations, and a copy of customer data
  sitting outside the pruner with no provenance is exactly the thing nobody
  notices until it matters.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @sources ~w(manual trace import)

  schema "atelier_fixtures" do
    field(:subject, :string, default: "agent")
    field(:agent_id, :binary_id)
    field(:tool_name, :string)
    field(:composition_id, :binary_id)
    field(:name, :string)
    field(:description, :string)
    field(:input, :map, default: %{})
    field(:source, :string, default: "manual")
    field(:source_ref, :map, default: %{})

    timestamps()
  end

  @doc false
  def changeset(fixture, attrs) do
    fixture
    |> cast(attrs, [
      :subject,
      :agent_id,
      :tool_name,
      :composition_id,
      :name,
      :description,
      :input,
      :source,
      :source_ref
    ])
    |> validate_required([:subject, :name, :input, :source])
    |> validate_inclusion(:subject, Atelier.Subject.kinds())
    |> validate_inclusion(:source, @sources)
    |> validate_subject()
    |> validate_input()
    |> unique_constraint([:agent_id, :name])
    |> unique_constraint([:tool_name, :name])
    |> unique_constraint([:composition_id, :name])
  end

  # A tool fixture has to say which tool and a chain fixture which chain. An
  # agent fixture may be unattached — a shared input every agent can be run
  # against — which is why only the other two are required to name a thing.
  defp validate_subject(changeset) do
    case get_field(changeset, :subject) do
      "tool" -> validate_required(changeset, [:tool_name])
      "composition" -> validate_required(changeset, [:composition_id])
      _ -> changeset
    end
  end

  # A fixture with no messages produces a request with nothing to answer, which
  # fails at the provider rather than here — so it is caught here instead. A
  # tool fixture is called, not asked, so what it needs is arguments.
  defp validate_input(changeset) do
    input = get_field(changeset, :input)

    case {get_field(changeset, :subject), input} do
      {"tool", %{"arguments" => %{}}} -> changeset
      {"tool", %{arguments: %{}}} -> changeset
      {"tool", _} -> add_error(changeset, :input, "must contain the tool's arguments")
      {_, %{"messages" => [_ | _]}} -> changeset
      {_, %{messages: [_ | _]}} -> changeset
      _ -> add_error(changeset, :input, "must contain at least one message")
    end
  end

  @doc "The arguments a tool fixture calls its tool with."
  @spec arguments(t()) :: map()
  def arguments(%__MODULE__{input: %{"arguments" => args}}) when is_map(args), do: args
  def arguments(%__MODULE__{}), do: %{}

  def sources, do: @sources

  @type t :: %__MODULE__{}
end
