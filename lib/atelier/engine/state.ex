defmodule Atelier.Engine.State do
  @moduledoc """
  What a composition run knows so far, and the rules about who may change it.

  One map per run, stored on the run's `execution`. A node declares what it
  reads and what it writes; the engine hands it only the keys it asked for and
  merges back only the keys it promised. Both halves matter: the first makes a
  node's inputs explicit enough to reason about, and the second stops a node
  from quietly becoming the reason another one broke.

  The chain vocabulary is sugar over this. `accumulate` reads everything
  written so far, `last_message` reads what the immediately preceding node
  wrote — so a chain author never meets the map, while a supervisor author
  needs it, because choosing the next specialist means seeing what the last one
  already tried.

  Internal. The public API is `Atelier`.
  """

  @type t :: %{
          optional(String.t()) => term()
        }

  @doc "A fresh state, holding whatever the run was started with."
  @spec new(map()) :: t()
  def new(input) when is_map(input), do: stringify(input)

  @doc """
  The slice of `state` a node declared it reads.

  `accumulate` and `last_message` are the chain presets: the first takes
  everything, the second takes what the named node wrote.
  """
  @spec read(t(), map(), keyword()) :: map()
  def read(state, node, opts \\ []) do
    case node["reads"] do
      "accumulate" -> state
      nil -> state
      keys when is_list(keys) -> Map.take(state, keys)
      "last_message" -> Map.take(state, List.wrap(Keyword.get(opts, :from, [])))
      _other -> %{}
    end
  end

  @doc """
  Merge what a node produced, refusing anything it did not declare.

  A node writing an undeclared key is a bug in the node, and it is caught here
  rather than after it has overwritten something. The alternative — merging
  whatever arrives — is how one node silently becomes the reason another fails.
  """
  @spec merge(t(), map(), map()) :: {:ok, t()} | {:error, String.t()}
  def merge(state, node, produced) when is_map(produced) do
    produced = stringify(produced)
    declared = node["writes"] |> List.wrap() |> MapSet.new()

    case Enum.reject(Map.keys(produced), &MapSet.member?(declared, &1)) do
      [] ->
        {:ok, Map.merge(state, produced)}

      undeclared ->
        {:error,
         "#{node["label"] || node["id"]} wrote #{Enum.map_join(undeclared, ", ", &inspect/1)}, " <>
           "which it does not declare"}
    end
  end

  def merge(_state, _node, _produced), do: {:error, "a node must produce a map"}

  @doc "The keys a run's input supplies, for validating a topology against it."
  @spec supplied(map()) :: [String.t()]
  def supplied(input) when is_map(input), do: input |> stringify() |> Map.keys()
  def supplied(_input), do: []

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp stringify(other), do: other
end
