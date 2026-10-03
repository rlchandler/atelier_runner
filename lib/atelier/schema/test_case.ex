defmodule Atelier.Schema.TestCase do
  @moduledoc """
  An input, and what has to be true about the answer.

  Belongs to the **agent**, not a version. That is the regression library: a case
  written while iterating on v3 keeps asserting against v11, and it is what makes
  a suite something other than a smoke test for the most recent change.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Atelier.Tests.Assertion

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  @statuses ~w(active quarantined retired)
  @origins ~w(ui repo import promoted)

  schema "atelier_test_cases" do
    # An agent case asks a model something and has a fixture; a tool case asks an
    # implementation something and has arguments. One table, one runner, one
    # report — a parallel model would mean checking two places to learn whether
    # everything passed.
    field(:subject, :string, default: "agent")
    field(:tool_name, :string)
    field(:composition_id, :binary_id)

    # A tool case's arguments used to live here. They now come from its
    # fixture; this stays readable for cases written before that.
    field(:arguments, :map)

    field(:agent_id, :binary_id)
    field(:name, :string)
    field(:description, :string)
    field(:fixture_id, :binary_id)
    field(:assertions, {:array, :map}, default: [])

    # A stub is half a scenario and the assertions are the other half, so they
    # live together: one fixture then drives "when infracost says $400" and
    # "when infracost errors" as two cases over the same messages.
    field(:tool_stubs, :map, default: %{})

    # Not an outcome — a class. A stubbed case is deterministic enough for CI
    # and proves the prompt; an integration case executes the tools and is the
    # only thing that proves the tool.
    field(:test_class, :string, default: "stubbed")

    field(:samples, :integer, default: 1)
    field(:pass_threshold, :integer, default: 1)
    field(:required, :boolean, default: false)

    field(:status, :string, default: "active")
    field(:quarantined_at, :utc_datetime_usec)
    field(:quarantine_reason, :string)
    field(:retired_at, :utc_datetime_usec)
    field(:retired_reason, :string)

    field(:origin, :string, default: "ui")

    # A recorded provider response, so the deterministic assertions can run with
    # no provider call and no key. `pending_review` is set when a re-record
    # changed an outcome — a finding, not maintenance.
    field(:cassette, :map)
    field(:cassette_model, :string)
    field(:cassette_recorded_at, :utc_datetime_usec)
    field(:cassette_pending_review, :boolean, default: false)
    field(:cassette_pending_detail, :string)

    timestamps()
  end

  @classes ~w(replay stubbed integration)

  @castable [
    :subject,
    :tool_name,
    :composition_id,
    :arguments,
    :agent_id,
    :name,
    :description,
    :fixture_id,
    :assertions,
    :tool_stubs,
    :test_class,
    :samples,
    :pass_threshold,
    :required,
    :status,
    :quarantined_at,
    :quarantine_reason,
    :retired_at,
    :retired_reason,
    :origin,
    :cassette,
    :cassette_model,
    :cassette_recorded_at,
    :cassette_pending_review,
    :cassette_pending_detail
  ]

  @doc """
  The runtime mode this case's class implies.

  A class is not an outcome and not a request: it is what the case *is*. A
  replay case makes one model call and runs no agent; a stubbed case runs the
  agent with its tools answered from the case; an integration case executes
  them. Anything unrecognised is stubbed, because the safe reading of a value
  nobody recognises is the one that runs nothing.
  """
  @spec run_mode(t()) :: :replay | :stubbed | :integration
  def run_mode(%__MODULE__{test_class: "integration"}), do: :integration
  def run_mode(%__MODULE__{test_class: "replay"}), do: :replay
  def run_mode(%__MODULE__{}), do: :stubbed

  @doc "The classes a case may be."
  @spec classes() :: [String.t()]
  def classes, do: @classes

  @doc "Whether this case executes real tools."
  @spec integration?(t()) :: boolean()
  def integration?(%__MODULE__{} = test_case), do: run_mode(test_case) == :integration

  @doc false
  def changeset(test_case, attrs) do
    test_case
    |> cast(attrs, @castable)
    |> validate_required([:name, :assertions])
    |> validate_inclusion(:subject, Atelier.Subject.kinds())
    |> validate_subject()
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:origin, @origins)
    |> validate_number(:samples, greater_than: 0)
    |> validate_number(:pass_threshold, greater_than: 0)
    |> validate_assertions()
    |> validate_threshold()
    |> unique_constraint([:agent_id, :name])
    |> unique_constraint([:tool_name, :name])
    |> unique_constraint([:composition_id, :name])
  end

  # A case has to name what it is about. An agent case with no agent, or a tool
  # case with no tool, would run against nothing and report as a skip forever.
  defp validate_subject(changeset) do
    case get_field(changeset, :subject) do
      "tool" ->
        if get_field(changeset, :tool_name),
          do: changeset,
          else: add_error(changeset, :tool_name, "is required for a tool case")

      "composition" ->
        if get_field(changeset, :composition_id),
          do: changeset,
          else: add_error(changeset, :composition_id, "is required for a composition case")

      _ ->
        if get_field(changeset, :agent_id),
          do: changeset,
          else: add_error(changeset, :agent_id, "is required for an agent case")
    end
  end

  @doc "Whether this case exercises a tool rather than an agent."
  @spec tool?(t()) :: boolean()
  def tool?(%__MODULE__{subject: "tool"}), do: true
  def tool?(%__MODULE__{}), do: false

  @doc "Whether this case exercises a composition end to end."
  @spec composition?(t()) :: boolean()
  def composition?(%__MODULE__{subject: "composition"}), do: true
  def composition?(%__MODULE__{}), do: false

  @doc "What this case is about."
  @spec subject(t()) :: Atelier.Subject.t() | nil
  def subject(%__MODULE__{} = test_case), do: Atelier.Subject.of(test_case)

  # An assertion nobody can evaluate reports as a failure, and a suite that fails
  # for its own reasons is a suite people learn to ignore. Catch it at authoring.
  defp validate_assertions(changeset) do
    assertions = get_field(changeset, :assertions) || []

    cond do
      assertions == [] ->
        add_error(changeset, :assertions, "a case needs at least one assertion")

      invalid = Enum.find_value(assertions, &invalid_reason/1) ->
        add_error(changeset, :assertions, invalid)

      true ->
        changeset
    end
  end

  defp invalid_reason(assertion) do
    case Assertion.validate(assertion) do
      :ok -> nil
      {:error, reason} -> "invalid assertion: #{inspect(reason)}"
    end
  end

  # A threshold above the sample count can never be met, so the case would fail
  # every run forever and look like a real regression.
  defp validate_threshold(changeset) do
    samples = get_field(changeset, :samples) || 1
    threshold = get_field(changeset, :pass_threshold) || 1

    if threshold > samples do
      add_error(changeset, :pass_threshold, "cannot exceed samples (#{samples})")
    else
      changeset
    end
  end

  @doc "Whether this case blocks a publish right now."
  @spec blocking?(t()) :: boolean()
  def blocking?(%__MODULE__{required: true, status: "active"}), do: true
  def blocking?(%__MODULE__{}), do: false

  def statuses, do: @statuses

  @type t :: %__MODULE__{}
end
