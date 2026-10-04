defmodule Atelier.Runs.Execution do
  @moduledoc """
  Running a definition against an input, and recording what happened.

  The half of `Atelier.Runs` that runs things. Reading runs back — lists,
  comparisons, reviews — needs the database and stays in `Atelier.Runs`, which
  delegates here for the rest, so either name works where both are present.

  Every write goes through `Atelier.Store`, so a run recorded by a runner in a
  sandbox lands in the same table, numbered by the same rules, as one recorded
  in-process.

  What a run *does* depends on its mode (`Atelier.Runtime`). `:replay` is
  one request to a chat model and executes nothing — the default. `:stubbed`
  runs the real agent with its middleware and answers each tool call from the
  case's stubs. `:integration` executes the tools for real, and is gated well
  before it reaches here.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Actor
  alias Atelier.Config
  alias Atelier.Definition
  alias Atelier.Request
  alias Atelier.Schema.Fixture
  alias Atelier.Schema.Run
  alias Atelier.Store
  alias Atelier.Subject
  alias Atelier.Tools.Implementations

  @doc """
  Run `definition` against `fixture` for a subject, and record the result.

  The first argument is an `Atelier.Subject`, or an agent id as every call site
  passed before subjects existed.

  Options:

    * `:model` — override the definition's model spec, which is how one fixture
      is run across several models at once
    * `:label` — a name for this run
    * `:parent_run_id` — records that this run forked from another
    * `:version_id` — the version this definition came from, when it has one
    * `:target` — `{:draft, id}`, `{:version, number}`, or `{:working, hash}`:
      what this run was against, as a reader would name it
    * `:mode` — `:replay` (default), `:stubbed`, or `:integration`
    * `:tool_stubs` — what each tool returns, for `:stubbed`
    * `:middleware` — per-run overrides of the definition's stack
    * `:iteration` — for a node run, which attempt at that node this was
    * `:trusted` — a host's own production run, which no refusal applies to
    * `:stream` — stream what the agent does, as it does it: a name, or `true`
      for this run's id. See `Atelier.Stream`

  A failure to build the request is recorded as an errored run rather than
  returned as a bare error: an attempt that failed because a required context
  variable was missing is a result worth keeping, and dropping it means the same
  mistake gets made again with nothing to show for the first time.
  """
  @spec run(Subject.t() | String.t(), Definition.t(), Fixture.t() | map(), keyword()) ::
          {:ok, Run.t()} | {:error, term()}
  def run(subject_or_id, %Definition{} = definition, fixture_or_input, opts \\ []) do
    subject = Subject.from(subject_or_id)
    {fixture_id, input} = resolve_input(fixture_or_input)

    # The id is decided here rather than by the insert, so the trace the
    # runtime captures can name the run that produced it.
    #
    # `:into` and not `:run_id`. `run_id` is a *correlation* field in more than
    # one host's `config :atelier, correlation:`, so a host's `build_opts/2`
    # passes it as "which of my runs is this about" — and the engine merges those
    # opts over its own. The two meanings collided silently: every node of a
    # composition wrote into one row keyed by the host's run, so the claim rows
    # stayed empty and the second node overwrote the first. Nothing failed; the
    # record was simply wrong.
    run_id = Keyword.get(opts, :into) || Ecto.UUID.generate()
    opts = Keyword.put(opts, :node_run_id, run_id)

    # A stream, when one was asked for: the runtime is handed an emitter for
    # what the agent does, and a run that is not one node of a composition opens
    # and closes the stream itself. A node's stream is the composition's, which
    # the engine opens and closes.
    stream = Atelier.Stream.resolve(Keyword.get(opts, :stream), run_id)
    nested? = not is_nil(Keyword.get(opts, :node_id))
    meta = [run_id: run_id, node_id: Keyword.get(opts, :node_id), iteration: opts[:iteration]]

    opts =
      if stream,
        do:
          opts
          |> Keyword.put(:on_event, Atelier.Stream.emitter(stream, meta))
          |> Keyword.put(:stream_id, stream),
        else: opts

    unless nested? do
      Atelier.Stream.emit(
        stream,
        :started,
        %{"agent_key" => definition.agent_key, "mode" => to_string(opts[:mode] || :replay)},
        meta
      )
    end

    # No `seq`, and no label unless the caller named one: the store allocates
    # the first and counts samples for the second, on the side that has the
    # database, so two runners recording at once cannot both take the same one.
    base =
      subject
      |> Subject.columns()
      |> Map.merge(target_attrs(opts))
      |> Map.merge(%{
        id: run_id,
        version_id: Keyword.get(opts, :version_id),
        definition_hash: Definition.content_hash(definition),
        fixture_id: fixture_id,
        parent_run_id: Keyword.get(opts, :parent_run_id),
        iteration: Keyword.get(opts, :iteration),
        mode: to_string(Keyword.get(opts, :mode, :replay))
      })
      |> put_label(Keyword.get(opts, :label))

    result =
      case Request.build(definition, input, opts) do
        {:ok, request} ->
          execute(base, definition, input, request, opts)

        {:error, reason} ->
          insert(Map.merge(base, %{request: %{}, status: "error", error: describe(reason)}))
      end

    unless nested?, do: close_stream(stream, result, meta)
    result
  end

  # `done` with how it ended, or `error` with why — the event a listener waits
  # for before it reads the recorded run.
  defp close_stream(nil, _result, _meta), do: :ok

  defp close_stream(stream, {:ok, %Run{status: "error", error: error}}, meta),
    do: Atelier.Stream.emit(stream, :error, %{"message" => error || "failed"}, meta)

  defp close_stream(stream, {:ok, %Run{status: status}}, meta),
    do: Atelier.Stream.emit(stream, :done, %{"status" => status}, meta)

  defp close_stream(stream, {:error, reason}, meta),
    do: Atelier.Stream.emit(stream, :error, %{"message" => describe(reason)}, meta)

  @doc """
  The working copy a captured request implies: its prompt as sent — rendered,
  so no context variables — and its provider, model, and parameters, over
  `agent_key`. Re-running it unchanged hashes the same as the baseline, so the
  re-run reads as a sample rather than a change.
  """
  @spec captured_definition(String.t(), map()) :: {:ok, Definition.t()} | {:error, term()}
  def captured_definition(agent_key, request) when is_map(request) do
    params = request["params"] || %{}

    Definition.new(%{
      agent_key: agent_key,
      system_prompt: request["system"] || "",
      model:
        %{
          "provider" => request["provider"],
          "model" => request["model"],
          "temperature" => params["temperature"],
          "max_tokens" => params["max_tokens"]
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()
    })
  end

  @doc """
  Run one definition against several fixtures, or one fixture across several
  models — the two shapes of a batch.

  Sequential on purpose. These are real provider calls that cost real money, and
  a parallel batch that half-fails leaves a bill and an unclear picture.
  """
  @spec batch(Subject.t() | String.t(), Definition.t(), [Fixture.t() | map()], keyword()) ::
          [Run.t()]
  def batch(subject_or_id, %Definition{} = definition, inputs, opts \\ []) do
    Enum.map(inputs, fn input ->
      case run(subject_or_id, definition, input, opts) do
        {:ok, run} -> run
        {:error, _} -> nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Re-run from `run`, recording that this attempt came from it.

  This is what "editing a completed run" means: the parent is preserved exactly
  as it was, and the new attempt hangs off it. History becomes a tree, and the
  branches that were tried and rejected stay visible — which is usually the part
  that stops the same idea being tried twice.
  """
  @spec fork(Run.t(), Definition.t(), keyword()) :: {:ok, Run.t()} | {:error, term()}
  def fork(%Run{} = run, %Definition{} = definition, opts \\ []) do
    input =
      case run.fixture_id && Store.get_fixture(run.fixture_id) do
        {:ok, %Fixture{} = fixture} -> fixture
        _ -> %{"messages" => run.request["messages"] || [], "tools" => run.request["tools"] || []}
      end

    run(Subject.of(run), definition, input, Keyword.put(opts, :parent_run_id, run.id))
  end

  # `request` is still built and still recorded even for the agent modes: it is
  # the resolved prompt, model and tool schemas, which is what a reader wants to
  # see when asking what this run was actually given.
  defp execute(base, definition, input, request, opts) do
    mode = Keyword.get(opts, :mode, :replay)

    case refuse(definition, mode, opts) do
      nil -> dispatch(base, definition, input, request, mode, opts)
      reason -> insert(Map.merge(base, %{request: request, status: "error", error: reason}))
    end
  end

  @doc """
  Why `definition` may not be run in `mode`, or nil.

  Checked here rather than at the screen, because a screen is one way in. The two
  refusals are about different things: whether this person may make something
  happen at all, and whether these particular tools may ever be executed.
  """
  @spec refuse(Definition.t(), atom(), keyword()) :: String.t() | nil
  def refuse(definition, mode, opts) do
    # A host's own production run — a worker driving the engine — is
    # not a person at a screen, and the tools it executes are the tools
    # production executes. The host says so by passing `trusted: true`,
    # which nothing in the builder ever does. Nothing below applies to it.
    if Keyword.get(opts, :trusted, false) == true do
      nil
    else
      spend_refusal() || mode_refusal(definition, mode, opts)
    end
  end

  @doc "The sentence a run gets when this node may not spend, or nil."
  @spec spend_refusal() :: String.t() | nil
  def spend_refusal do
    if Config.spend?(),
      do: nil,
      else: "this node may not spend on a provider: the host's spend switch is off"
  end

  defp mode_refusal(definition, :integration, opts) do
    actor = Keyword.get(opts, :actor)
    dangerous = Implementations.not_invocable(definition.tools)

    cond do
      not Actor.can?(actor, :execute) ->
        "running tools for real needs the execute permission"

      dangerous != [] ->
        "#{Enum.join(dangerous, ", ")} #{if length(dangerous) == 1, do: "has", else: "have"} " <>
          "effects and no declared sandbox, so #{if length(dangerous) == 1, do: "it", else: "they"} " <>
          "cannot be executed from here"

      true ->
        nil
    end
  end

  defp mode_refusal(_definition, _mode, _opts), do: nil

  defp dispatch(base, definition, input, request, mode, opts) do
    case Config.runtime() do
      nil ->
        insert(
          Map.merge(base, %{request: request, status: "error", error: "no runtime configured"})
        )

      runtime ->
        if mode in Map.get(runtime.capabilities(), :modes, []) do
          record(base, request, runtime.run(definition, input, Keyword.put(opts, :mode, mode)))
        else
          insert(
            Map.merge(base, %{
              request: request,
              status: "error",
              error: "this node cannot run in #{mode} mode"
            })
          )
        end
    end
  end

  # An interrupt is a completed run that stopped somewhere specific, not a
  # failure: the agent did exactly what it was told to do when it reached a tool
  # somebody has to approve.
  defp record(base, request, {:ok, execution}), do: insert(completed(base, request, execution))

  defp record(base, request, {:interrupt, execution, interrupt_data}) do
    base
    |> completed(request, execution)
    |> Map.merge(%{status: "interrupted", error: describe(interrupt_data)})
    |> insert()
  end

  defp record(base, request, {:error, reason}) do
    insert(Map.merge(base, %{request: request, status: "error", error: describe(reason)}))
  end

  defp completed(base, request, execution) do
    Map.merge(base, %{
      request: request,
      status: "completed",
      mode: to_string(execution[:mode] || :replay),
      response: execution[:final_message] || %{},
      execution: stringify_execution(execution),
      token_usage: execution[:token_usage] || %{},
      latency_ms: execution[:latency_ms]
    })
  end

  # Stored as a plain JSON-safe map: the column is `:map`, and an atom-keyed
  # struct-ish thing that round-trips as string keys is how two readers of the
  # same row end up disagreeing about which it is.
  defp stringify_execution(execution) do
    %{
      "mode" => to_string(execution[:mode] || :replay),
      "interactions" => execution[:interactions] || [],
      "middleware" => execution[:middleware] || [],
      "stubbed_tools" => execution[:stubbed_tools] || [],
      "state" => execution[:state] || %{}
    }
  end

  @doc """
  Record a run row directly: insert it, or record into the row with its id.

  For the tool runner and the engine, which produce a result without going
  through a chat model. The store allocates `seq` for a new row.
  """
  @spec insert(map()) :: {:ok, Run.t()} | {:error, term()}
  def insert(attrs), do: Store.record_run(attrs)

  @doc false
  # The one sanctioned update: a composition run is opened before its nodes
  # run and closed once when they are done. Everything else is append-only.
  def close(%Run{} = run, attrs), do: Store.update_run(run, attrs)

  @doc false
  def target_attrs(opts) do
    case Keyword.get(opts, :target) do
      {kind, ref} -> %{target_kind: to_string(kind), target_ref: ref && to_string(ref)}
      _ -> %{}
    end
  end

  defp resolve_input(%Fixture{} = fixture), do: {fixture.id, fixture.input}
  defp resolve_input(input) when is_map(input), do: {nil, input}

  defp put_label(base, nil), do: base
  defp put_label(base, label), do: Map.put(base, :label, label)

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
