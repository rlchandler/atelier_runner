defmodule Atelier.Middleware.Implementations do
  @moduledoc """
  The code behind the middleware catalog, as the place that runs agents sees it.

  Which middleware this node has an implementation for, and the names a
  definition's middleware list refers to. The half of `Atelier.Middleware` an
  agent needs at run time; authoring and versioning contracts stays with the
  database. `Atelier.Middleware` delegates here.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Config

  @doc "Whether an implementation for `name` resolves on this node."
  @spec implemented?(String.t()) :: boolean()
  def implemented?(name) do
    case registry() do
      nil -> false
      registry -> registry.implemented?(name)
    end
  end

  @doc "The implementing module for `name`, or nil."
  @spec implementation(String.t()) :: module() | nil
  def implementation(name) do
    case registry() do
      nil -> nil
      registry -> registry.implementation(name)
    end
  end

  @doc "Middleware named by a definition that nothing implements here."
  @spec unimplemented([map()]) :: [String.t()]
  def unimplemented(entries) do
    entries
    |> names()
    |> Enum.reject(&implemented?/1)
    |> Enum.sort()
  end

  @doc """
  The names a definition's middleware list refers to.

  Tolerates the older shape, `%{"module" => "Sagents.Middleware.Summarization"}`,
  which is what definitions adopted before contracts existed still carry. The
  last segment of the module is the name, which is exactly how the contracts are
  seeded from them.
  """
  @spec names([map()]) :: [String.t()]
  def names(entries) do
    entries
    |> List.wrap()
    |> Enum.map(&name_of/1)
    |> Enum.reject(&is_nil/1)
  end

  defp name_of(%{"name" => name}) when is_binary(name), do: name
  defp name_of(%{name: name}) when is_binary(name), do: name

  defp name_of(%{"module" => module}) when is_binary(module),
    do: module |> String.split(".") |> List.last()

  defp name_of(_entry), do: nil

  defp registry, do: Config.middleware_registry()
end
