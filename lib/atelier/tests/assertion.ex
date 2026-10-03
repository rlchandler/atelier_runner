defmodule Atelier.Tests.Assertion do
  @moduledoc """
  One claim about what an agent produced, and how to check it.

  "Expected output" is not one thing when the output comes from a model, so
  assertions are tiered by how deterministic they are:

    * **structural** — did it call the right tool, with the right arguments; does
      the output conform to the declared schema; was there an error. Stable
      claims about *behaviour*, which survive the model rewording its prose. This
      is the backbone, and the only tier that gates a build by default.
    * **budget** — latency, tokens, cost under a ceiling.
    * **textual** — contains, does not contain, matches, equals. Deterministic,
      but brittle against a model that says the same thing differently.
    * **snapshot** — unchanged from a recorded baseline. Any change fails until a
      human re-approves it.
    * **semantic** — an LLM judging against a rubric. Genuinely
      non-deterministic, costs an extra call per assertion, and never gates.

  Two more apply to a tool rather than an agent:

    * **tool_schema** — does the contract accept the arguments it claims to, and
      reject the ones it should. No execution, no cost, no model: the cheapest
      real assertion in the system, and the only one available for a tool that
      must never be invoked.
    * **tool_result** — run the implementation and check what came back. Gated
      by whether the tool declared how it can be run safely, because the tools
      most worth exercising are the ones most dangerous to guess about.

  An assertion is data: `%{"tier" => _, "kind" => _, "config" => %{}}`. It has to
  be, because the same assertion is stored in the database, exported to JSON for
  a repository, and sent between environments.

  Internal. The public API is `Atelier`.
  """

  @tiers ~w(structural budget textual snapshot semantic tool_schema tool_result)

  @kinds %{
    "structural" =>
      ~w(tool_called tool_not_called tool_arguments no_error matches_output_schema turns_at_most
         node_completed node_not_run node_before path_was node_attempts_at_most),
    "budget" => ~w(latency_under tokens_under),
    "textual" => ~w(contains not_contains matches equals),
    "snapshot" => ~w(unchanged),
    "semantic" => ~w(judge),
    # Tool tiers. `tool_schema` needs no execution at all — it asks whether the
    # contract accepts what it claims to; `tool_result` runs the implementation
    # and is gated separately (`Atelier.Tools.invocable?/1`).
    "tool_schema" => ~w(accepts rejects),
    "tool_result" => ~w(ok error contains matches)
  }

  @doc "Every supported tier."
  @spec tiers() :: [String.t()]
  def tiers, do: @tiers

  @doc "The kinds available in a tier."
  @spec kinds(String.t()) :: [String.t()]
  def kinds(tier), do: Map.get(@kinds, tier, [])

  @doc "Whether a tier applies to a tool rather than an agent."
  @spec tool_tier?(String.t()) :: boolean()
  def tool_tier?(tier), do: tier in ~w(tool_schema tool_result)

  @doc "Whether a tier gates a build by default."
  @spec gating?(String.t()) :: boolean()
  def gating?("semantic"), do: false
  def gating?(tier), do: tier in @tiers

  @doc """
  Validate an assertion's shape.

  Rejected at authoring rather than at evaluation: an assertion nobody can
  evaluate would report as a failure, and a suite that fails for its own reasons
  is a suite people learn to ignore.
  """
  @spec validate(map()) :: :ok | {:error, term()}
  def validate(%{"tier" => tier, "kind" => kind} = assertion) do
    cond do
      tier not in @tiers -> {:error, {:unknown_tier, tier}}
      kind not in kinds(tier) -> {:error, {:unknown_kind, tier, kind}}
      not is_map(Map.get(assertion, "config", %{})) -> {:error, :config_must_be_a_map}
      true -> :ok
    end
  end

  def validate(_assertion), do: {:error, :missing_tier_or_kind}

  @doc """
  Evaluate one assertion against one run.

  `run` is an `Atelier.Schema.Run` — a request, a response, and what it
  cost. Returns the assertion echoed back with an outcome and a human-readable
  reason, because a bare `false` tells nobody what to fix.
  """
  @spec evaluate(map(), map()) :: map()
  def evaluate(assertion, run) do
    {outcome, detail} = check(assertion["tier"], assertion["kind"], config(assertion), run)

    Map.merge(assertion, %{"outcome" => to_string(outcome), "detail" => detail})
  end

  defp config(assertion), do: Map.get(assertion, "config") || %{}

  # --- structural ------------------------------------------------------------

  defp check("structural", "tool_called", %{"name" => name}, run) do
    if name in tool_names(run),
      do: {:pass, "called #{name}"},
      else: {:fail, "did not call #{name}; called #{called_summary(run)}"}
  end

  # A prompt change that sends an agent round the loop three more times has
  # changed its cost and its latency even when the answer is the same, and
  # nothing else here would notice.
  defp check("structural", "turns_at_most", %{"count" => limit}, run) do
    turns = length(interactions(run))

    if turns <= limit,
      do: {:pass, "took #{turns} turn(s)"},
      else: {:fail, "took #{turns} turns, more than the #{limit} this case allows"}
  end

  defp check("structural", "tool_not_called", %{"name" => name}, run) do
    if name in tool_names(run),
      do: {:fail, "called #{name}, which this case forbids"},
      else: {:pass, "did not call #{name}"}
  end

  defp check("structural", "tool_arguments", %{"name" => name} = config, run) do
    expected = Map.get(config, "arguments") || %{}

    case Enum.find(tool_calls(run), &(&1["name"] == name)) do
      nil ->
        {:fail, "did not call #{name} at all"}

      call ->
        actual = call["arguments"] || %{}
        mismatched = for {k, v} <- expected, Map.get(actual, k) != v, do: k

        if mismatched == [],
          do: {:pass, "#{name} called with the expected arguments"},
          else: {:fail, "#{name} arguments differed: #{Enum.join(mismatched, ", ")}"}
    end
  end

  # --- the path a composition took ------------------------------------------
  #
  # A composition run records the nodes it completed, by id, and the order it
  # completed them in; an agent run records neither and cannot satisfy any of
  # these. The assertions name a node the way a person does — by its label —
  # and it is resolved through the topology the run was started from, so an
  # assertion survives a relabelling only if the label is what the author
  # meant, and survives a reordering always.

  defp check("structural", "node_completed", %{"name" => name}, run) do
    if name in completed_labels(run),
      do: {:pass, "#{name} completed"},
      else: {:fail, "#{name} did not complete (completed: #{path_text(run)})"}
  end

  # The other half of a router's test. "It took the cheap branch" is only half
  # an assertion; "and it did not take the expensive one" is the rest.
  defp check("structural", "node_not_run", %{"name" => name}, run) do
    if name in completed_labels(run),
      do: {:fail, "#{name} ran, which this case forbids (path: #{path_text(run)})"},
      else: {:pass, "#{name} did not run"}
  end

  # Ordering without pinning the whole path, which is what a fan-out needs: the
  # judge runs after both writers, and the two writers have no order at all.
  defp check("structural", "node_before", %{"first" => first, "then" => then_name}, run) do
    path = completed_labels(run)

    case {Enum.find_index(path, &(&1 == first)), Enum.find_index(path, &(&1 == then_name))} do
      {nil, _} ->
        {:fail, "#{first} did not run (path: #{path_text(run)})"}

      {_, nil} ->
        {:fail, "#{then_name} did not run (path: #{path_text(run)})"}

      {a, b} when a < b ->
        {:pass, "#{first} ran before #{then_name}"}

      _ ->
        {:fail, "#{then_name} ran before #{first} (path: #{path_text(run)})"}
    end
  end

  # The exact route, in order. Brittle on purpose: a case that says "this is
  # the path" is asserting the arrangement's whole behaviour, and a change to
  # it should be somebody's decision rather than a silent pass.
  defp check("structural", "path_was", %{"nodes" => expected}, run) do
    actual = completed_labels(run)

    if actual == expected,
      do: {:pass, "took #{path_text(run)}"},
      else: {:fail, "took #{path_text(run)}, not #{Enum.join(expected, " → ")}"}
  end

  # A node that only ever passes on its third repair is a node whose
  # verification or prompt is wrong, and nothing else here would notice: the
  # run completes, and completes expensively.
  defp check("structural", "node_attempts_at_most", %{"name" => name, "max" => max}, run) do
    case attempts_at(run, name) do
      nil ->
        {:fail, "#{name} did not run (path: #{path_text(run)})"}

      attempts when attempts <= max ->
        {:pass, "#{name} took #{attempts} attempt(s)"}

      attempts ->
        {:fail, "#{name} took #{attempts} attempts, more than the #{max} this case allows"}
    end
  end

  defp check("structural", "no_error", _config, run) do
    case run.status do
      "completed" -> {:pass, "completed"}
      status -> {:fail, "run #{status}: #{run.error || "no detail"}"}
    end
  end

  defp check("structural", "matches_output_schema", config, run) do
    required = Map.get(config, "required") || []

    case decode_json(response_text(run)) do
      {:ok, decoded} when is_map(decoded) ->
        missing = Enum.reject(required, &Map.has_key?(decoded, &1))

        if missing == [],
          do: {:pass, "structured output present"},
          else: {:fail, "missing keys: #{Enum.join(missing, ", ")}"}

      _ ->
        {:fail, "response was not a JSON object"}
    end
  end

  # --- budget ----------------------------------------------------------------

  defp check("budget", "latency_under", %{"ms" => limit}, run) do
    case run.latency_ms do
      nil -> {:fail, "no latency recorded"}
      ms when ms <= limit -> {:pass, "#{ms}ms"}
      ms -> {:fail, "#{ms}ms exceeds #{limit}ms"}
    end
  end

  defp check("budget", "tokens_under", %{"total" => limit}, run) do
    total = run.token_usage |> Map.values() |> Enum.filter(&is_number/1) |> Enum.sum()

    if total <= limit,
      do: {:pass, "#{total} tokens"},
      else: {:fail, "#{total} tokens exceeds #{limit}"}
  end

  # --- textual ---------------------------------------------------------------

  defp check("textual", "contains", %{"text" => text}, run) do
    if String.contains?(response_text(run), text),
      do: {:pass, "found #{inspect(text)}"},
      else: {:fail, "did not contain #{inspect(text)}"}
  end

  defp check("textual", "not_contains", %{"text" => text}, run) do
    if String.contains?(response_text(run), text),
      do: {:fail, "contained #{inspect(text)}, which this case forbids"},
      else: {:pass, "did not contain #{inspect(text)}"}
  end

  defp check("textual", "matches", %{"pattern" => pattern}, run) do
    case Regex.compile(pattern) do
      {:ok, regex} ->
        if Regex.match?(regex, response_text(run)),
          do: {:pass, "matched /#{pattern}/"},
          else: {:fail, "did not match /#{pattern}/"}

      {:error, _} ->
        {:error, "invalid pattern /#{pattern}/"}
    end
  end

  defp check("textual", "equals", %{"text" => text}, run) do
    actual = response_text(run)

    if actual == text,
      do: {:pass, "exact match"},
      else: {:fail, "expected #{inspect(text)}, got #{inspect(String.slice(actual, 0, 120))}"}
  end

  # --- snapshot --------------------------------------------------------------

  defp check("snapshot", "unchanged", config, run) do
    case Map.get(config, "baseline") do
      nil ->
        {:error, "no baseline recorded yet — approve one to start comparing"}

      baseline ->
        if baseline == response_text(run) do
          {:pass, "unchanged"}
        else
          ops = Atelier.TextDiff.lines(baseline, response_text(run))
          %{added: added, removed: removed} = Atelier.TextDiff.summary(ops)
          {:fail, "changed from the approved baseline: +#{added} −#{removed} lines"}
        end
    end
  end

  # --- semantic --------------------------------------------------------------

  # Declared, deliberately not evaluated yet. A judge is another model call with
  # its own non-determinism, and reporting "not evaluated" is honest where
  # silently passing would be a green tick nobody earned.
  defp check("semantic", "judge", _config, _run) do
    {:error, "semantic judging is not implemented yet; this assertion did not run"}
  end

  # --- tools --------------------------------------------------------------

  # `run` for a tool case carries the arguments sent and the result returned,
  # shaped the same way an agent run is, so every helper below still applies.
  defp check("tool_schema", "accepts", _config, run) do
    case run.response do
      %{"schema_valid" => true} -> {:pass, "arguments satisfy the contract"}
      %{"schema_errors" => errors} -> {:fail, "rejected: #{Enum.join(List.wrap(errors), "; ")}"}
      _ -> {:error, "no schema check was performed"}
    end
  end

  defp check("tool_schema", "rejects", _config, run) do
    case run.response do
      %{"schema_valid" => false} ->
        {:pass, "arguments correctly rejected"}

      %{"schema_valid" => true} ->
        {:fail, "the contract accepted arguments this case expects it to reject"}

      _ ->
        {:error, "no schema check was performed"}
    end
  end

  defp check("tool_result", "ok", _config, run) do
    case run.status do
      "completed" -> {:pass, "returned successfully"}
      _ -> {:fail, "tool failed: #{run.error || "no detail"}"}
    end
  end

  defp check("tool_result", "error", config, run) do
    expected = Map.get(config, "message")

    cond do
      run.status == "completed" ->
        {:fail, "expected an error, the tool succeeded"}

      is_binary(expected) and not String.contains?(run.error || "", expected) ->
        {:fail, "errored with #{inspect(run.error)}, expected it to mention #{inspect(expected)}"}

      true ->
        {:pass, "errored as expected"}
    end
  end

  defp check("tool_result", "contains", %{"text" => text}, run) do
    if String.contains?(tool_output(run), text),
      do: {:pass, "result contains #{inspect(text)}"},
      else: {:fail, "result did not contain #{inspect(text)}"}
  end

  defp check("tool_result", "matches", %{"pattern" => pattern}, run) do
    case Regex.compile(pattern) do
      {:ok, regex} ->
        if Regex.match?(regex, tool_output(run)),
          do: {:pass, "result matched /#{pattern}/"},
          else: {:fail, "result did not match /#{pattern}/"}

      {:error, _} ->
        {:error, "invalid pattern /#{pattern}/"}
    end
  end

  defp check(tier, kind, _config, _run), do: {:error, "cannot evaluate #{tier}/#{kind}"}

  # A tool's result may be a string, a map, or anything else its implementation
  # returns; textual assertions need one shape.
  defp tool_output(run) do
    case run.response do
      %{"result" => result} when is_binary(result) -> result
      %{"result" => result} -> inspect(result)
      _ -> ""
    end
  end

  # --- helpers ---------------------------------------------------------------

  # Every tool call in the run, across every turn.
  #
  # It used to read `run.response`, which is one turn — right when a run was one
  # provider call and wrong the moment a run could take four. An agent that calls
  # `run_infracost` on turn two would have looked, to `tool_called`, exactly like
  # one that never called it.
  defp tool_calls(run) do
    case interactions(run) do
      [] -> from_response(run)
      turns -> Enum.flat_map(turns, &(&1["tool_calls"] || []))
    end
  end

  defp from_response(run) do
    case run.response do
      %{"tool_calls" => calls} when is_list(calls) -> calls
      _ -> []
    end
  end

  defp interactions(%{execution: %{"interactions" => turns}}) when is_list(turns), do: turns
  defp interactions(_run), do: []

  defp tool_names(run), do: Enum.map(tool_calls(run), & &1["name"])

  defp called_summary(run) do
    case tool_names(run) do
      [] -> "no tools"
      names -> Enum.join(names, ", ")
    end
  end

  # The *final* message. Textual assertions are about what the agent ended up
  # saying: "contains" against a four-turn execution would otherwise be
  # ambiguous — contains where?
  defp response_text(run) do
    case run.response do
      %{"content" => content} when is_binary(content) -> content
      _ -> ""
    end
  end

  defp decode_json(text) do
    Jason.decode(text)
  rescue
    _ -> :error
  end

  # The nodes of the version this run was started from, or none when the run is
  # not a composition run at all.
  defp composition_nodes(run) do
    with %{"composition_version_id" => id} when is_binary(id) <- run.execution || %{},
         {:ok, version} <- Atelier.Store.composition_version(id) do
      Atelier.Compositions.Topology.nodes(version.topology)
    else
      _ -> []
    end
  end

  # What a person calls each node, keyed by the id everything else records.
  defp labels_by_id(run),
    do: Map.new(composition_nodes(run), &{&1["id"], &1["label"] || &1["id"]})

  # The path, in the order the engine completed it. A node that ran more than
  # once appears once, at the point it finally completed, because a repair is
  # an attempt at a step of the path and not another step.
  defp completed_labels(run) do
    labels = labels_by_id(run)
    completed = (run.execution || %{})["completed"] || %{}

    (run.execution || %{})["log"]
    |> List.wrap()
    |> Enum.filter(&(&1["iteration"] == Map.get(completed, &1["node"])))
    |> Enum.map(&Map.get(labels, &1["node"], &1["node"]))
  end

  defp path_text(run) do
    case completed_labels(run) do
      [] -> "nothing"
      path -> Enum.join(path, " → ")
    end
  end

  # How many times a node was tried. The iteration it completed on is the
  # count, because the engine numbers attempts from one.
  defp attempts_at(run, name) do
    labels = labels_by_id(run)
    completed = (run.execution || %{})["completed"] || %{}

    Enum.find_value(completed, fn {id, iteration} ->
      Map.get(labels, id, id) == name && iteration
    end)
  end
end
