defmodule Atelier.Tools.Registry do
  @moduledoc """
  How this library asks its host which tools actually exist as code.

  The split this behaviour enforces is the security boundary of the whole
  package. A tool has two halves:

    * the **contract** — name, description, and input schema. This is what the
      model sees, it is data, and the builder owns and versions it.
    * the **implementation** — the Elixir that runs. This stays in the host,
      reviewed as code.

  Authoring behaviour through a web form is remote code execution with a nicer
  UI, so the library has no mechanism for it and will not grow one. What it can
  do is *check*: `implemented?/1` is what makes "this definition names a tool
  nothing implements" a problem caught at review rather than a failure in
  production, in front of someone who did not write it.

      config :atelier, tool_registry: MyApp.AtelierToolRegistry
  """

  @doc "Whether a tool name resolves to an implementation on this node."
  @callback implemented?(name :: String.t()) :: boolean()

  @doc "Every tool name that has an implementation here."
  @callback implementations() :: [String.t()]

  @doc """
  Run a tool, for a tool experiment.

  The one callback that executes anything, and the reason it is the host's job:
  the library owns no behaviour and should not be able to invoke any. What it can
  do is *ask*, and only after `Atelier.invocable?/1` has said the tool
  declared how it can be run safely.

  A host that never wants a tool invoked from the builder can implement this as
  `{:error, :not_permitted}` and lose nothing else.
  """
  @callback invoke(name :: String.t(), args :: map(), context :: map()) ::
              {:ok, term()} | {:error, term()}

  @doc """
  What the implementation says it fulfils, or nil.

      %{inputs: ["path"], output: %{"type" => "string", "description" => "..."}}

  `nil` means it declares nothing, and nothing is not a pass — see
  the fulfilment check. The names are the arguments the code actually
  reads; the output is the shape it returns. Both belong in the implementing
  module, beside the code they describe, where the compiler can require them and
  a reviewer sees them in the same diff as the behaviour.
  """
  @callback declaration(name :: String.t()) :: map() | nil

  @doc """
  The implementing module for a name, or nil.

  Displayed in the catalog so a reader can go and look at the code, which is the
  natural next question after "what does this tool do".
  """
  @callback implementation(name :: String.t()) :: module() | nil
end
