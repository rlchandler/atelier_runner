defmodule Atelier.Schema.TestResult do
  @moduledoc """
  How one case fared in one suite run.

  `samples_run` and `samples_passed` are kept rather than collapsed to a boolean,
  because the trend is often more useful than the verdict: a case going 5/5 →
  5/5 → 4/5 → 3/5 across versions is visibly degrading while still passing its
  threshold, and a boolean would hide that entirely.

  Internal. The public API is `Atelier`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec, updated_at: false]

  @outcomes ~w(pass fail error not_evaluated)

  schema "atelier_test_results" do
    field(:test_run_id, :binary_id)
    field(:test_case_id, :binary_id)
    field(:outcome, :string)
    field(:samples_run, :integer, default: 0)
    field(:samples_passed, :integer, default: 0)
    field(:assertion_results, {:array, :map}, default: [])
    field(:run_ids, {:array, :binary_id}, default: [])
    field(:required, :boolean, default: false)

    timestamps()
  end

  @doc false
  def changeset(result, attrs) do
    result
    |> cast(attrs, [
      :test_run_id,
      :test_case_id,
      :outcome,
      :samples_run,
      :samples_passed,
      :assertion_results,
      :run_ids,
      :required
    ])
    |> validate_required([:test_run_id, :test_case_id, :outcome])
    |> validate_inclusion(:outcome, @outcomes)
  end

  def outcomes, do: @outcomes

  @type t :: %__MODULE__{}
end
