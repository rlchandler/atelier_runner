defmodule Atelier.Engine.Node do
  @moduledoc """
  Running one node: resolve its agent, build its input, execute, verify, repair.

  Everything here is per node and pattern-agnostic. Which node runs next is the
  engine's question and the topology's answer; this module only knows how to
  run the one it was handed.

  The host is consulted three times — for the node's context, for the agent
  options, and for a verification the node names — through
  `Atelier.Engine.Host`. All three are optional, and a composition with no host
  runs fine without them.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Engine.Host
  alias Atelier.Resolver
  alias Atelier.Runs.Execution, as: Runs
  alias Atelier.Schema.Run
  alias Atelier.Subject

  @doc """
  Run `node` and return what it produced, as a map keyed by what it writes.

  A node that writes one key gets the answer text under it. A node that writes
  several is expected to produce a map itself, which is how a planner emits
  more than one thing.
  """
  @spec run(Run.t(), map(), Run.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(composition_run, node, claim_run, inputs, opts \\ []) do
    with {:ok, definition} <- resolve(node) do
      attempt(composition_run, node, claim_run, definition, inputs, opts, 0)
    end
  end

  # Execute, verify, and on a failed verification hand the node back what was
  # wrong and let it try again, up to its budget.
  #
  # This module's own first line promised "resolve, execute, verify, repair" and
  # did the first three. The chain runner it replaced repaired, and the one host
  # running a real composition relies on it: its Terraform node writes HCL,
  # `tofu validate` says what is wrong with it, and the node fixes it — three
  # attempts, because the second one usually lands. Without repair a build failed
  # on the first invalid brace.
  #
  # A repair is not a retry. A retry re-runs a node that errored, from the
  # outside, deliberately; a repair is inside one visit and the node never knows
  # it was not the first attempt except by what it is told.
  defp attempt(composition_run, node, claim_run, definition, inputs, opts, repairs) do
    with {:ok, answer} <- execute(composition_run, node, claim_run, definition, inputs, opts),
         :ok <- verify(composition_run, node, answer) do
      {:ok, produced(node, answer)}
    else
      {:error, reason} ->
        cond do
          not repairable?(node, repairs) ->
            {:error, reason}

          # A node may send an *earlier* node back instead of retrying itself,
          # which is the only sensible answer for a check this node cannot fix:
          # `tofu plan` failing says the Terraform is wrong, and the node that
          # writes Terraform is upstream. The engine owns that, because it means
          # un-completing part of the run — see `Atelier.Engine.rewind/3`.
          from = repair_from(node) ->
            {:repair_from, from, reason}

          true ->
            payload = %{attempt: repairs + 1, reason: reason}
            Host.on_node(:repairing, composition_run, node, payload)
            Atelier.Engine.stream_node(composition_run, node, :repairing, %{run: claim_run})

            attempt(
              composition_run,
              node,
              claim_run,
              definition,
              repair_input(inputs, reason),
              opts,
              repairs + 1
            )
        end
    end
  end

  defp repairable?(node, repairs) do
    case repair_max(node) do
      nil -> false
      max -> repairs < max
    end
  end

  defp repair_max(%{"repair" => %{"max" => max}}) when is_integer(max), do: max
  defp repair_max(%{"repair" => %{max: max}}) when is_integer(max), do: max
  defp repair_max(_node), do: nil

  defp repair_from(%{"repair" => %{"from" => from}}) when is_binary(from) and from != "", do: from
  defp repair_from(%{"repair" => %{from: from}}) when is_binary(from) and from != "", do: from
  defp repair_from(_node), do: nil

  # Under its own key rather than appended to the prompt, so a node that reads
  # named inputs sees it as one more named input and the text a person wrote
  # stays the text a person wrote.
  defp repair_input(inputs, reason),
    do: Map.put(inputs, "repair", to_text_reason(reason))

  defp to_text_reason(reason) when is_binary(reason), do: reason
  defp to_text_reason(reason), do: inspect(reason)

  # `Resolver.resolve/2` answers with a definition or raises; a node that pins a
  # version asks for that one, and a node that does not follows live.
  defp resolve(node) do
    opts = if version = node["agent_version"], do: [version: version], else: []

    case Resolver.resolve(node["agent_key"], opts) do
      %Atelier.Definition{} = definition -> {:ok, definition}
      other -> {:error, "cannot resolve #{node["agent_key"]}: #{inspect(other)}"}
    end
  rescue
    error -> {:error, "cannot resolve #{node["agent_key"]}: #{Exception.message(error)}"}
  end

  defp execute(composition_run, node, claim_run, definition, inputs, opts) do
    mode = String.to_existing_atom(composition_run.execution["mode"] || "replay")

    run_opts =
      [
        mode: mode,
        tool_stubs: composition_run.execution["tool_stubs"] || %{},
        parent_run_id: composition_run.id,
        composition_run_id: composition_run.id,
        node_id: node["id"],
        node_label: node["label"],
        # The row already has a label — `claim/2` wrote the node's, with which
        # visit this is. Without saying so here, recording the run into that row
        # overwrote it with the generic one `Runs.run/4` builds, and the record
        # stopped saying which node each attempt was.
        label: claim_run.label,
        iteration: claim_run.iteration,
        actor: Keyword.get(opts, :actor),
        trusted: composition_run.execution["trusted"] == true,
        into: claim_run.id
      ]
      |> Keyword.merge(host_opts(composition_run, node, mode))
      # The library's own keys win. A host's `build_opts/2` is for what only the
      # host knows; it does not get to say which row the engine writes into, and
      # it used to, because `run_id` means one thing to a correlation table and
      # another to `Runs.run/4`.
      |> Keyword.put(:into, claim_run.id)
      |> Keyword.put(:node_id, node["id"])
      |> Keyword.put(:parent_run_id, composition_run.id)
      # The composition's stream, so one subscription follows every node.
      |> Keyword.put(:stream, Atelier.Engine.stream_of(composition_run))

    input = %{
      "messages" => messages(node, inputs),
      "context" => Map.merge(inputs, Host.node_context(composition_run, node))
    }

    case Runs.run(Subject.of(composition_run), definition, input, run_opts) do
      {:ok, %Run{status: "completed"} = run} -> {:ok, answer_of(run)}
      {:ok, %Run{} = run} -> {:error, run.error || run.status}
      {:error, reason} -> {:error, reason}
    end
  end

  # What the node is asked.
  #
  # A node with nothing upstream is handed the run's own messages — it is the
  # start of the run, and that is the request. A node with something upstream is
  # handed it as text, which is the hand-off a chain step has always had.
  #
  # The order matters and was once the other way round: a node that reads
  # `"accumulate"` is handed the *whole* state, and the run's original messages
  # are in there. Preferring them meant the second step of every chain asked the
  # model the original question again instead of reading what the first step
  # answered — a run that completed, looked fine, and had no hand-off in it.
  #
  # A repair's reason (`repair_input/2`) is not upstream. Taken for it, an entry
  # node's repair was handed the reason alone: the run's messages went, and the
  # second attempt was asked to fix an answer to a question it never saw.
  defp messages(node, inputs) do
    case Map.drop(inputs, ["messages", "repair"]) do
      upstream when upstream == %{} -> own_messages(node, inputs)
      _upstream -> [%{"role" => "user", "content" => rendered(node, inputs)}]
    end
  end

  # The run's own messages, plus this node's instruction if it has one, and
  # the repair's reason if it's being repaired. The instruction used to be
  # dropped here: `rendered/2` appends it, and an entry node never reaches
  # `rendered/2` — so the one place a per-node prompt matters most, a router's
  # classifier, was the one place it did nothing.
  defp own_messages(node, inputs) do
    case Map.get(inputs, "messages") do
      messages when is_list(messages) and messages != [] ->
        messages ++ instruction(node) ++ repair(inputs)

      _ ->
        [%{"role" => "user", "content" => rendered(node, inputs)}]
    end
  end

  defp instruction(%{"prompt" => prompt}) when is_binary(prompt) and prompt != "",
    do: [%{"role" => "user", "content" => prompt}]

  defp instruction(_node), do: []

  defp repair(%{"repair" => reason}),
    do: [%{"role" => "user", "content" => "# repair\n" <> to_text(reason)}]

  defp repair(_inputs), do: []

  defp rendered(node, inputs) do
    body =
      inputs
      |> Map.drop(["messages"])
      |> Enum.sort()
      |> Enum.map_join("\n\n", fn {key, value} -> "# #{key}\n#{to_text(value)}" end)

    case node["prompt"] do
      nil -> body
      extra -> body <> "\n\n" <> extra
    end
  end

  defp verify(composition_run, node, answer) do
    case node["verify"] do
      nil -> :ok
      name -> Host.verify(composition_run, node, name, answer)
    end
  end

  # One declared write takes the answer; several means the node produced a map
  # of its own, which is how a planner emits more than one thing at a time.
  defp produced(node, answer) do
    case List.wrap(node["writes"]) do
      [] -> %{}
      [key] -> %{key => answer}
      keys when is_map(answer) -> Map.take(answer, keys)
      keys -> Map.new(keys, &{&1, answer})
    end
  end

  defp answer_of(%Run{response: %{"content" => content}}) when not is_nil(content), do: content
  defp answer_of(%Run{response: %{"text" => text}}) when not is_nil(text), do: text
  defp answer_of(%Run{response: response}) when is_map(response), do: response
  defp answer_of(_run), do: ""

  defp host_opts(composition_run, node, mode) do
    opts = Host.build_opts(composition_run, node)
    if mode == :integration, do: opts, else: Keyword.delete(opts, :tools)
  end

  defp to_text(value) when is_binary(value), do: value
  defp to_text(value), do: inspect(value)
end
