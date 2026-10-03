defmodule Atelier.Tools.Modules do
  @moduledoc """
  The tool registry, read from `config :atelier, tools: [...]`.

  The shipped `Atelier.Tools.Registry`. A host lists the modules that
  implement `Atelier.Tool` and this answers every question the library asks
  about them — which names exist, which module backs each, what it declares,
  and how to run it. A host with unusual needs — tools discovered at runtime,
  say — implements the behaviour itself and names it as `:tool_registry`;
  most hosts never do.

  Reads config on every call rather than at compile time: the list is small,
  and a registry that has to be recompiled to notice a new module is a
  registry somebody forgets to recompile.

  Internal. The public API is `Atelier`; what a host writes is `Atelier.Tool`.
  """

  @behaviour Atelier.Tools.Registry

  @doc "The modules the host listed."
  @spec modules() :: [module()]
  def modules, do: Atelier.Config.env(:tools, [])

  @impl Atelier.Tools.Registry
  def implemented?(name), do: implementation(name) != nil

  @impl Atelier.Tools.Registry
  def implementations,
    do: modules() |> Enum.map(&name_of/1) |> Enum.reject(&is_nil/1) |> Enum.sort()

  @impl Atelier.Tools.Registry
  def implementation(name) when is_binary(name), do: Enum.find(modules(), &(name_of(&1) == name))

  @impl Atelier.Tools.Registry
  def declaration(name) do
    case implementation(name) do
      nil ->
        nil

      module ->
        # A listed module that lacks the callbacks is one the compiler would
        # have refused, so this guards a module loaded from somewhere the host
        # does not control. It answers "declares nothing", which fails loudly
        # at the fulfilment check rather than passing quietly.
        if function_exported?(module, :inputs, 0) and function_exported?(module, :output, 0) do
          %{inputs: module.inputs(), output: module.output()}
        else
          nil
        end
    end
  end

  @impl Atelier.Tools.Registry
  def invoke(name, args, context) do
    case implementation(name) do
      nil -> {:error, :not_implemented}
      module -> module.run(args, context)
    end
  rescue
    # A tool that raises is a result about the tool, not a crash of whatever
    # called it.
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, "tool exited: #{inspect(reason)}"}
  end

  @doc """
  Whether the model's arguments are ones the contract allows.

  Required keys must be present, and when the schema closes itself with
  `additionalProperties: false` nothing else may be. Deliberately not a JSON
  Schema validator: types and nested shapes are the tool body's to check, and
  a contract that needs `oneOf` to describe itself is one a model will also
  struggle with.
  """
  @spec check_args(map(), map() | nil) :: :ok | {:error, String.t()}
  def check_args(_args, nil), do: :ok

  def check_args(args, schema) when is_map(args) and is_map(schema) do
    given = args |> Map.keys() |> MapSet.new(&to_string/1)

    missing =
      schema |> Map.get("required", []) |> Enum.reject(&MapSet.member?(given, to_string(&1)))

    extra =
      if Map.get(schema, "additionalProperties", true) == false do
        allowed = schema |> Map.get("properties", %{}) |> Map.keys() |> MapSet.new()
        Enum.reject(given, &MapSet.member?(allowed, &1))
      else
        []
      end

    cond do
      missing != [] -> {:error, "missing required argument(s): #{Enum.join(missing, ", ")}"}
      extra != [] -> {:error, "unexpected argument(s): #{Enum.join(Enum.sort(extra), ", ")}"}
      true -> :ok
    end
  end

  def check_args(_args, _schema), do: {:error, "tool arguments must be an object"}

  @doc """
  Every listed module that cannot serve as a tool, with the reason.

  For a host's own test: a module in the list that is not loaded, does not
  implement `Atelier.Tool`, or whose `name/0` collides with another's is a
  tool that looks registered and is not.
  """
  @spec problems() :: [String.t()]
  def problems do
    modules = modules()

    not_tools =
      for module <- modules,
          not tool?(module),
          do: "#{inspect(module)} does not implement Atelier.Tool"

    duplicates =
      modules
      |> Enum.filter(&tool?/1)
      |> Enum.group_by(&name_of/1)
      |> Enum.filter(fn {_name, mods} -> length(mods) > 1 end)
      |> Enum.map(fn {name, mods} -> "#{inspect(name)} is claimed by #{inspect(mods)}" end)

    not_tools ++ duplicates
  end

  defp tool?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :name, 0) and
      function_exported?(module, :run, 2)
  end

  defp name_of(module), do: if(tool?(module), do: module.name(), else: nil)
end
