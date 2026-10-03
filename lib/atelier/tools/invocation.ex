defmodule Atelier.Tools.Invocation do
  @moduledoc """
  Exercising one tool on its own — no agent, no model, no prompt.

  Two levels, and the difference between them is the whole safety story.

  **Schema conformance** asks whether the contract accepts the arguments it
  claims to. It executes nothing, costs nothing, needs no key, and is available
  for every tool including the ones that must never be run. For something like
  `run_opentofu` it is the only honest assertion available, and it is not a
  consolation prize: "the contract says `path` is required and the model keeps
  omitting it" is a real bug that this catches.

  **Invocation** runs the implementation. Gated by
  `Atelier.Tools.invocable?/1`, which is true for a tool declared
  side-effect-free and for one that has declared *how* it can be run safely — a
  scratch workspace, a dry-run flag. A tool with neither is never invoked, and
  the absence of a declaration reads as a refusal rather than as permission.

  The result is a recorded `Atelier.Schema.Run` with a tool subject, so every
  existing assertion, result row, report, and screen works unchanged — and a
  tool run can be promoted to a case the way an agent run can.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Config
  alias Atelier.Runs.Execution
  alias Atelier.Schema.Fixture
  alias Atelier.Schema.Run
  alias Atelier.Schema.TestCase
  alias Atelier.Schema.ToolContract
  alias Atelier.Store
  alias Atelier.Subject
  alias Atelier.Tools.Implementations

  @doc """
  Run a tool case, as far as it is safe to, and record the run.

  Always performs the schema check. Invokes only when the case's class asks for
  it — `invoke` — or, for a case written before classes named it, when an
  assertion needs a result. A case whose assertions are all schema-level should
  not cause an execution nobody wanted.
  """
  @spec run(TestCase.t()) :: Run.t()
  def run(%TestCase{} = test_case) do
    args = arguments(test_case)

    case Implementations.contract(test_case.tool_name) do
      nil ->
        record(test_case.tool_name, nil, test_case.fixture_id, args, :schema,
          status: "error",
          error: "no contract named #{test_case.tool_name}",
          response: %{}
        )

      contract ->
        execute(contract, test_case.fixture_id, args, mode(test_case))
    end
  end

  @doc """
  Run a tool fixture directly, in `mode:` `:schema` or `:invoke`.

  `target` is the contract, or a target wrapping one. This is the tool's
  equivalent of running an agent fixture: a single run to look at, promote to a
  case, or discard.
  """
  @spec run_fixture(Fixture.t(), ToolContract.t() | map(), keyword()) ::
          {:ok, Run.t()} | {:error, term()}
  def run_fixture(%Fixture{subject: "tool"} = fixture, target, opts \\ []) do
    contract =
      case target do
        %ToolContract{} = contract -> contract
        %{definition: %ToolContract{} = contract} -> contract
        _ -> Implementations.contract(fixture.tool_name)
      end

    case contract do
      nil ->
        {:error, "no contract named #{fixture.tool_name}"}

      contract ->
        {:ok,
         execute(
           contract,
           fixture.id,
           Fixture.arguments(fixture),
           Keyword.get(opts, :mode, :schema)
         )}
    end
  end

  # A case's arguments come from its fixture; a case written before fixtures
  # existed for tools still carries its own.
  defp arguments(%TestCase{fixture_id: nil, arguments: args}), do: args || %{}

  defp arguments(%TestCase{fixture_id: id, arguments: args}) do
    case Store.get_fixture(id) do
      {:ok, %Fixture{} = fixture} -> Fixture.arguments(fixture)
      _ -> args || %{}
    end
  end

  defp mode(%TestCase{test_class: "invoke"}), do: :invoke
  defp mode(%TestCase{test_class: "schema"}), do: :schema

  defp mode(%TestCase{assertions: assertions}) do
    if Enum.any?(assertions, &(&1["tier"] == "tool_result")), do: :invoke, else: :schema
  end

  defp execute(contract, fixture_id, args, mode) do
    schema = check_schema(contract, args)
    name = contract.name

    cond do
      mode == :invoke and schema.valid? and Implementations.invocable?(contract) ->
        invoke(contract, fixture_id, args, schema)

      mode == :invoke and schema.valid? ->
        # The refusal is the feature. A tool that has not said how it can be
        # run safely is not run, and the run says so rather than reporting a
        # pass nobody earned.
        record(name, contract, fixture_id, args, :invoke,
          status: "error",
          error: "#{name} has not declared a sandbox, so it is never invoked",
          response: response(schema, %{})
        )

      true ->
        # Schema-only, or the arguments never passed the contract in the first
        # place: running the tool on arguments it rejects would be testing the
        # implementation's tolerance for garbage, not its behaviour.
        record(name, contract, fixture_id, args, :schema,
          status: if(schema.valid?, do: "completed", else: "error"),
          error: if(schema.valid?, do: nil, else: Enum.join(schema.errors, "; ")),
          response: response(schema, %{})
        )
    end
  end

  @doc """
  Whether a case's arguments satisfy the contract.

  Deliberately a simple structural check — required keys and declared types — not
  a full JSON Schema implementation. A tool contract that needs `oneOf` and
  conditional subschemas to describe its inputs is a tool contract a model will
  also struggle with, and pulling in a validator to support that would be
  enabling the wrong thing.
  """
  @spec check_schema(ToolContract.t(), map()) :: %{valid?: boolean(), errors: [String.t()]}
  def check_schema(%ToolContract{input_schema: schema}, args) do
    required = Map.get(schema, "required") || []
    properties = Map.get(schema, "properties") || %{}

    missing = for key <- required, not Map.has_key?(args, key), do: "missing #{key}"

    wrong_type =
      for {key, value} <- args,
          spec = Map.get(properties, key),
          is_map(spec),
          declared = spec["type"],
          is_binary(declared),
          not matches_type?(value, declared),
          do: "#{key} should be #{declared}"

    unexpected =
      if Map.get(schema, "additionalProperties") == false do
        for {key, _value} <- args, not Map.has_key?(properties, key), do: "unexpected #{key}"
      else
        []
      end

    errors = missing ++ wrong_type ++ unexpected
    %{valid?: errors == [], errors: errors}
  end

  defp invoke(contract, fixture_id, args, schema) do
    started = System.monotonic_time(:millisecond)
    result = Config.tool_registry().invoke(contract.name, args, %{})
    elapsed = System.monotonic_time(:millisecond) - started

    case result do
      {:ok, value} ->
        record(contract.name, contract, fixture_id, args, :invoke,
          status: "completed",
          latency_ms: elapsed,
          response: response(schema, %{"result" => value})
        )

      {:ok, value, _processed} ->
        record(contract.name, contract, fixture_id, args, :invoke,
          status: "completed",
          latency_ms: elapsed,
          response: response(schema, %{"result" => value})
        )

      {:error, reason} ->
        record(contract.name, contract, fixture_id, args, :invoke,
          status: "error",
          error: to_string_reason(reason),
          latency_ms: elapsed,
          response: response(schema, %{})
        )
    end
  end

  # Persisted like every other run, so it has a sequence number, a target, and
  # a place on the tool's Runs screen. When the row cannot be written — no
  # repo, in a test that never configured one — the unsaved struct still
  # carries everything an assertion reads.
  defp record(tool_name, contract, fixture_id, args, mode, attrs) do
    subject = Subject.tool(tool_name)

    base =
      subject
      |> Subject.columns()
      |> Map.merge(%{
        fixture_id: fixture_id,
        mode: to_string(mode),
        request: %{"tool" => tool_name, "arguments" => args},
        token_usage: %{},
        definition_hash: contract && contract.content_hash,
        target_kind: contract && "contract",
        target_ref: contract && to_string(contract.version),
        label: to_string(mode)
      })
      |> Map.merge(Map.new(attrs))

    try do
      case Execution.insert(base) do
        {:ok, run} -> run
        {:error, _changeset} -> struct(Run, base)
      end
    rescue
      _ -> struct(Run, base)
    end
  end

  defp response(schema, extra) do
    Map.merge(%{"schema_valid" => schema.valid?, "schema_errors" => schema.errors}, extra)
  end

  defp matches_type?(value, "string"), do: is_binary(value)
  defp matches_type?(value, "integer"), do: is_integer(value)
  defp matches_type?(value, "number"), do: is_number(value)
  defp matches_type?(value, "boolean"), do: is_boolean(value)
  defp matches_type?(value, "array"), do: is_list(value)
  defp matches_type?(value, "object"), do: is_map(value)
  # A type this build does not recognise is not a type this build should fail on.
  defp matches_type?(_value, _other), do: true

  defp to_string_reason(reason) when is_binary(reason), do: reason
  defp to_string_reason(reason), do: inspect(reason)
end
