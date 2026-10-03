defmodule Atelier.Request do
  @moduledoc """
  Builds a provider request from a definition and a test input.

  This is where a definition stops being data and becomes something that can be
  sent. Two jobs: fill the prompt's context variables, and assemble the
  provider-shaped map that `Atelier.Replay` sends.

  ## Context variables

  A prompt may reference declared variables as `{{name}}`. Values come from the
  fixture, falling back to each variable's declared default. A **required**
  variable with neither is an error returned here rather than a prompt shipped
  with a hole in it — the whole reason variables are declared rather than
  inferred is so this can be checked before anyone spends money on it.

  That strictness is right where a person is waiting to be told their fixture is
  incomplete, and wrong on a production hot path, where refusing to render means
  refusing to build an agent and a conversation dies over a variable somebody
  forgot to default. `render_system_leniently/2` is the same substitution with
  the other answer to that question: fill what it can, and hand back the names it
  could not, so the caller can be loud about it instead of silent.

  An undeclared `{{placeholder}}` is left alone. It is far more likely to be
  literal text the prompt wants than a variable somebody forgot to declare, and
  silently blanking it would be the worse failure.

  ## Tools

  Tools come from the **definition**, resolved through the catalog into the
  schemas the model is shown. That is the agent's own tool selection — the one
  the Tools screen edits and the publish gate checks — so a run exercises what
  the agent would actually be offered.

  It used to read them from the fixture and ignore the definition entirely, which
  meant toggling a tool on an agent changed nothing about any run, and a fixture
  that did not name tools ran an agent with none. The screen that configures tool
  selection had no effect on the screen that tests it.

  A fixture may still carry tools, and one captured from a real interaction does:
  replaying a trace should offer what was offered *then*, not what the agent
  names now. So a fixture's own list wins when it has one, and the definition
  fills in when it does not.

  Tools are carried as **schemas only** — name, description, parameters. There is
  no field here for a callable function and there will not be one: the request
  goes to a chat model that returns tool calls as data, and a request that could
  carry executable code would defeat that.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Definition

  @doc """
  Build the request for `definition` against `input`.

  `input` is a fixture's `input` map: `messages`, optional `context`, optional
  `tools`. `opts` may carry a `:model` override, which is how one fixture is run
  across several models at once.
  """
  @spec build(Definition.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def build(%Definition{} = definition, input, opts \\ []) when is_map(input) do
    context = fetch(input, "context") || %{}

    with {:ok, system} <- render_system(definition, context) do
      model = Keyword.get(opts, :model) || definition.model

      {:ok,
       %{
         "provider" => model["provider"],
         "model" => model["model"],
         "params" => params(model, opts),
         "system" => system,
         "messages" => fetch(input, "messages") || [],
         "tools" => tools(definition, input)
       }}
    end
  end

  # A captured fixture's own tools win; otherwise the definition's selection is
  # resolved through the catalog. A named tool with no contract is dropped rather
  # than sent as a hole — publishing already refuses that definition, and a run is
  # allowed to be more forgiving than a publish.
  defp tools(definition, input) do
    case fetch(input, "tools") do
      captured when is_list(captured) and captured != [] ->
        captured

      _ ->
        definition.tools
        |> List.wrap()
        |> Atelier.Tools.Implementations.contracts()
        |> Enum.map(&schema_for/1)
    end
  end

  # `parameters_schema`, not `input_schema`: this is the key the replay path
  # deserialises, and the two names disagreeing is how a tool reaches the model
  # with no parameters at all.
  defp schema_for(contract) do
    %{
      "name" => contract.name,
      "description" => contract.description || "",
      "parameters_schema" => contract.input_schema
    }
  end

  @doc """
  Fill a prompt's declared variables from `context`.

  Returns `{:error, {:missing_required_context, names}}` rather than rendering a
  prompt with gaps in it.
  """
  @spec render_system(Definition.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def render_system(%Definition{} = definition, context) when is_map(context) do
    case resolve(definition, context) do
      {values, []} -> {:ok, interpolate(definition.system_prompt, values)}
      {_values, names} -> {:error, {:missing_required_context, names}}
    end
  end

  @doc """
  Render, filling what it can and naming what it could not.

  The production counterpart to `render_system/2`. A required variable with no
  value renders empty and comes back in the second element; the caller decides
  how loudly to say so. Returning a prompt with a visible gap beats both
  alternatives: refusing to build the agent, and silently substituting a
  different prompt than the one somebody published.
  """
  @spec render_system_leniently(Definition.t(), map()) :: {String.t(), [String.t()]}
  def render_system_leniently(%Definition{} = definition, context) when is_map(context) do
    {values, missing} = resolve(definition, context)
    {interpolate(definition.system_prompt, values), missing}
  end

  @doc """
  Fill `text`'s `{{name}}` placeholders from `context`, by the definition's
  declared variables.

  The substitution the prompt gets, on any other string: a middleware option
  whose value is `"{{conversation_id}}"` is filled from the same context, by
  the same rules, so the two cannot disagree about a missing value. Names the
  definition does not declare are left as written.
  """
  @spec fill(Definition.t(), map(), String.t()) :: String.t()
  def fill(%Definition{} = definition, context, text) when is_map(context) and is_binary(text) do
    {values, _missing} = resolve(definition, context)
    interpolate(text, values)
  end

  # Every declared variable's value, and the names of the required ones that
  # have none. Shared so the two renderers cannot drift on what "missing" means.
  defp resolve(definition, context) do
    values =
      Map.new(definition.context_variables, fn variable ->
        {variable.name, value_for(variable, context)}
      end)

    missing =
      definition.context_variables
      |> Enum.filter(&(&1.required and is_nil(Map.get(values, &1.name))))
      |> Enum.map(& &1.name)

    {values, missing}
  end

  defp value_for(variable, context) do
    case fetch(context, variable.name) do
      nil -> variable.default
      value -> value
    end
  end

  # Only declared names are substituted; anything else is left as written.
  defp interpolate(prompt, values) when is_binary(prompt) do
    Enum.reduce(values, prompt, fn {name, value}, acc ->
      String.replace(acc, "{{#{name}}}", to_string(value || ""))
    end)
  end

  defp interpolate(prompt, _values), do: prompt || ""

  defp params(model, opts) do
    %{}
    |> put_if("temperature", Keyword.get(opts, :temperature) || model["temperature"])
    |> put_if("max_tokens", Keyword.get(opts, :max_tokens) || model["max_tokens"])
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp fetch(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, safe_atom(key))
  end

  defp fetch(_map, _key), do: nil

  defp safe_atom(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end
end
