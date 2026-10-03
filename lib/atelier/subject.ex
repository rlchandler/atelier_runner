defmodule Atelier.Subject do
  @moduledoc """
  What a fixture, a test case, or a run is about: an agent, a tool, or a
  composition.

  The three are tested the same way — a saved input, a case that says what must
  be true of the answer, a run that records what happened — and one struct
  naming the subject is what lets one set of tables, one runner, and one set of
  screens serve all three. The alternative was a table per subject, which is
  three places to learn whether everything passed.

  A subject is identified by what that kind of thing is identified by: an agent
  and a composition by id, a tool by its contract name, because a tool has no
  id that outlives its versions.

      Atelier.Subject.agent(agent)
      Atelier.Subject.tool("run_infracost")
      Atelier.Subject.composition(composition)

  """

  import Ecto.Query, only: [dynamic: 2]

  alias Atelier.Schema.Agent
  alias Atelier.Schema.Composition

  @enforce_keys [:kind, :id]
  defstruct [:kind, :id, :key]

  @typedoc "Which kind of thing."
  @type kind :: :agent | :tool | :composition

  @typedoc """
  A subject. `id` is the agent or composition id, or the tool name; `key` is the
  human-facing name when it is known, and is only for display.
  """
  @type t :: %__MODULE__{kind: kind(), id: String.t(), key: String.t() | nil}

  @kinds ~w(agent tool composition)

  @doc "An agent, by struct or id."
  @spec agent(Agent.t() | String.t()) :: t()
  def agent(%Agent{id: id, key: key}), do: %__MODULE__{kind: :agent, id: id, key: key}
  def agent(id) when is_binary(id), do: %__MODULE__{kind: :agent, id: id}

  @doc "A tool, by contract name."
  @spec tool(String.t()) :: t()
  def tool(name) when is_binary(name), do: %__MODULE__{kind: :tool, id: name, key: name}

  @doc "A composition, by struct or id."
  @spec composition(Composition.t() | String.t()) :: t()
  def composition(%Composition{id: id, key: key}),
    do: %__MODULE__{kind: :composition, id: id, key: key}

  def composition(id) when is_binary(id), do: %__MODULE__{kind: :composition, id: id}

  @doc "Every kind, as stored."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  Coerce what a caller handed over into a subject.

  A bare string is an agent id, because that is what every call site passed
  before subjects existed and none of them should have to change.
  """
  @spec from(t() | Agent.t() | Composition.t() | String.t()) :: t()
  def from(%__MODULE__{} = subject), do: subject
  def from(%Agent{} = agent), do: agent(agent)
  def from(%Composition{} = composition), do: composition(composition)
  def from(agent_id) when is_binary(agent_id), do: agent(agent_id)

  @doc "The columns that record a subject on a row."
  @spec columns(t()) :: map()
  def columns(%__MODULE__{kind: :agent, id: id}), do: %{subject: "agent", agent_id: id}
  def columns(%__MODULE__{kind: :tool, id: name}), do: %{subject: "tool", tool_name: name}

  def columns(%__MODULE__{kind: :composition, id: id}),
    do: %{subject: "composition", composition_id: id}

  @doc """
  The condition that scopes a query to a subject.

  Binds the first source, so it composes as `where: ^Subject.where(subject)` on
  any of the tables that carry the subject columns.
  """
  @spec where(t()) :: Ecto.Query.dynamic_expr()
  def where(%__MODULE__{kind: :agent, id: id}),
    do: dynamic([r], r.subject == "agent" and r.agent_id == ^id)

  def where(%__MODULE__{kind: :tool, id: name}),
    do: dynamic([r], r.subject == "tool" and r.tool_name == ^name)

  def where(%__MODULE__{kind: :composition, id: id}),
    do: dynamic([r], r.subject == "composition" and r.composition_id == ^id)

  @doc "The subject a row recorded, or nil when it recorded none."
  @spec of(map()) :: t() | nil
  def of(%{subject: "tool", tool_name: name}) when is_binary(name), do: tool(name)
  def of(%{subject: "composition", composition_id: id}) when is_binary(id), do: composition(id)
  def of(%{agent_id: id}) when is_binary(id), do: agent(id)
  def of(_row), do: nil

  @doc "Whether two subjects are the same thing."
  @spec same?(t(), t()) :: boolean()
  def same?(%__MODULE__{kind: kind, id: id}, %__MODULE__{kind: kind, id: id}), do: true
  def same?(_a, _b), do: false
end
