defmodule Atelier.Middleware.Modules do
  @moduledoc """
  The middleware registry: what the runtime ships, plus what the host adds.

  The shipped `Atelier.Middleware.Registry`. It holds no list of its own —
  middleware is a framework's idea, so the configured runtime declares what it
  has through `c:Atelier.Runtime.middleware_catalog/0` and this merges that
  with the host's own. A name is its last segment, `Summarization` rather than
  `Sagents.Middleware.Summarization`, because that is what a definition says
  and what a person reads. A host adds its own:

      config :atelier,
        middleware: [
          OnboardingStructured: [
            module: MyApp.Middleware.OnboardingStructured,
            description: "Reads the model's structured output and records the field.",
            mutates_state: false,
            options: [
              %{"name" => "field", "type" => "string", "required" => true}
            ]
          ]
        ]

  A bare module is accepted where the description can wait: `Audit: MyApp.Audit`.
  A host entry under a shipped name wins, which is how one is replaced.

  `Atelier.Middleware.seed/0`, where the database is, writes a contract for
  every registered name that has none.

  Internal. The public API is `Atelier`.
  """

  @behaviour Atelier.Middleware.Registry

  @impl Atelier.Middleware.Registry
  def implemented?(name), do: implementation(name) != nil

  @impl Atelier.Middleware.Registry
  def implementation(name) when is_binary(name) do
    case Map.get(entries(), name) do
      nil -> nil
      entry -> entry.module
    end
  end

  @impl Atelier.Middleware.Registry
  def implementations, do: entries() |> Map.keys() |> Enum.sort()

  @doc "Every registered middleware, by name: module, description, options, mutates_state."
  @spec entries() :: %{String.t() => map()}
  def entries do
    Map.merge(runtime_entries(), host_entries())
  end

  # A host entry under a shipped name wins, which is how one is replaced.
  defp runtime_entries do
    runtime = Atelier.Config.runtime()

    if runtime && Atelier.Config.exports?(runtime, :middleware_catalog, 0) do
      for {name, module, description, mutates, options} <- runtime.middleware_catalog(),
          Code.ensure_loaded?(module),
          into: %{},
          do:
            {name,
             %{module: module, description: description, mutates_state: mutates, options: options}}
    else
      %{}
    end
  end

  defp host_entries do
    :middleware
    |> Atelier.Config.env([])
    |> Enum.map(fn {name, spec} -> {to_string(name), normalise(spec)} end)
    |> Map.new()
  end

  defp normalise(module) when is_atom(module),
    do: %{module: module, description: nil, mutates_state: false, options: []}

  defp normalise(spec) when is_list(spec) or is_map(spec) do
    spec = Map.new(spec)

    %{
      module: Map.fetch!(spec, :module),
      description: Map.get(spec, :description),
      mutates_state: Map.get(spec, :mutates_state, false),
      options: Map.get(spec, :options, [])
    }
  end
end
