defmodule Atelier.Tools.Implementations do
  @moduledoc """
  The code behind the tool catalog, as the place that runs agents sees it.

  Which tools this node has an implementation for, running one, and whether a
  tool may be run at all. The half of `Atelier.Tools` an agent needs at run
  time; the other half — authoring and versioning contracts — needs the
  database and stays with it. `Atelier.Tools` delegates here, so either name
  works where both are present.

  The contracts it reads, it reads through `Atelier.Store`, so a runner with no
  database reads them from the runner API.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Config
  alias Atelier.Schema.ToolContract
  alias Atelier.Store

  @doc "Whether an implementation for `name` resolves on this node."
  @spec implemented?(String.t()) :: boolean()
  def implemented?(name), do: registry().implemented?(name)

  @doc "The implementing module for `name`, or nil."
  @spec implementation(String.t()) :: module() | nil
  def implementation(name), do: registry().implementation(name)

  @doc "Every tool name this node has code for."
  @spec implementations() :: [String.t()]
  def implementations, do: registry().implementations()

  @doc """
  Run a tool for real.

  The one call in this library that makes something happen, and it is a
  delegation: the host owns behaviour, and this asks. Callers are expected to
  have checked `invocable?/1` first — that check is about whether a tool *may*
  ever be run, and it is not this function's job to second-guess a caller that
  already made that decision.
  """
  @spec invoke(String.t(), map(), map()) :: {:ok, term()} | {:error, term()}
  def invoke(name, args, context), do: registry().invoke(name, args, context)

  @doc "What the implementation of `name` declares it fulfils, or nil."
  @spec declaration(String.t()) :: map() | nil
  def declaration(name) do
    registry = registry()

    if Config.exports?(registry, :declaration, 1) do
      registry.declaration(name)
    else
      nil
    end
  end

  @doc """
  The tools named by `definition` that nothing implements here.

  This is the check the publish gate runs. Empty means publishable; anything else
  is the list of promises the definition makes that this deployment cannot keep.
  """
  @spec unimplemented([String.t()]) :: [String.t()]
  def unimplemented(tool_names) when is_list(tool_names) do
    Enum.reject(tool_names, &implemented?/1)
  end

  @doc """
  Whether a tool may be invoked for real in a tool experiment.

  Side-effect-free tools may. Anything else may only if it has declared how it
  can be run safely — a scratch workspace, a dry-run flag. A tool with no
  declared sandbox is never invoked, which is why the absence of one reads as a
  refusal rather than as permission.
  """
  @spec invocable?(ToolContract.t()) :: boolean()
  def invocable?(%ToolContract{side_effect_free: true}), do: true

  def invocable?(%ToolContract{sandbox_mode: mode}) when is_map(mode) and map_size(mode) > 0,
    do: true

  def invocable?(%ToolContract{}), do: false

  @doc """
  Tools among `tool_names` that may never be executed from here.

  A tool is invocable when it is declared side-effect-free or declares how it can
  be run safely. Anything else is refused — the absence of a declaration reads as
  a refusal rather than as permission, which is the only safe default when the
  tool might be `run_opentofu`. A catalog that cannot be read refuses every one.
  """
  @spec not_invocable([String.t()]) :: [String.t()]
  def not_invocable([]), do: []

  def not_invocable(tool_names) when is_list(tool_names) do
    by_name = Map.new(contracts(tool_names), &{&1.name, &1})

    tool_names
    |> Enum.reject(fn name -> (contract = by_name[name]) && invocable?(contract) end)
    |> Enum.sort()
  end

  @doc """
  The current contract for each of `tool_names` the catalog has, in the order
  asked. A name the catalog does not have is left out, and so is every name when
  the catalog cannot be read.
  """
  @spec contracts([String.t()]) :: [ToolContract.t()]
  def contracts([]), do: []

  def contracts(tool_names) when is_list(tool_names) do
    case Store.tool_contracts(tool_names) do
      {:ok, contracts} ->
        by_name = Map.new(contracts, &{&1.name, &1})
        tool_names |> Enum.map(&by_name[&1]) |> Enum.reject(&is_nil/1)

      {:error, _reason} ->
        []
    end
  end

  @doc "The current contract named `name`, or nil."
  @spec contract(String.t()) :: ToolContract.t() | nil
  def contract(name) when is_binary(name), do: name |> List.wrap() |> contracts() |> List.first()

  defp registry, do: Config.tool_registry()
end
