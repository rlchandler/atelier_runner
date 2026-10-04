defmodule Atelier.Runtime do
  @moduledoc """
  How this library runs a definition — one seam, three modes.

  A definition describes an agent; something has to turn it into one and run it.
  That something is framework-specific, so it sits behind this behaviour, and the
  package ships `Atelier.Runtime.Sagents` so the ordinary consumer
  implements nothing.

  ## The three modes

    * `:replay` — one request to a chat model, no agent, no tools executed, one
      turn. Cheap, safe, and enough for most prompt work, so it is the default.
    * `:stubbed` — a real agent with its real middleware, run to completion, with
      every tool call answered from the case's stubs rather than executed.
    * `:integration` — the same, with tools actually executed.

  `:stubbed` and `:integration` are not two outcomes of one test; they are two
  **classes** of test. A stubbed run is deterministic enough for CI and proves
  the prompt; an integration run is the only thing that proves the tool.

  ## Why one seam rather than two

  Replay used to be its own behaviour. It is the same question — *run this
  definition against this input* — asked with a different budget, and splitting
  it meant two places to look, two things for a host to implement, and two
  shapes of result for the rest of the library to handle.

  One `execution()` comes back from all three, so a one-turn replay is a
  one-interaction execution rather than a different kind of thing.

  ## What crosses the boundary

  Plain maps. No framework struct reaches the rest of the library, which is what
  keeps a second adapter to one module rather than a rewrite.

      config :atelier, runtime: Atelier.Runtime.Sagents
  """

  alias Atelier.Definition

  @typedoc "How much of an agent to actually run. See the moduledoc."
  @type mode :: :replay | :stubbed | :integration

  @typedoc """
  One model call and what came of it.

  `tool_calls` is what the model asked for; `tool_results` is what it was told,
  whether that came from a stub or from running the thing.
  """
  @type interaction :: %{
          required(:request) => map(),
          required(:response) => map(),
          optional(:tool_calls) => [map()],
          optional(:tool_results) => [map()],
          optional(:token_usage) => map(),
          optional(:latency_ms) => non_neg_integer()
        }

  @typedoc """
  A whole run, however many turns it took.

  `interactions` is ordered. `final_message` is what the agent ended up saying,
  lifted out because most assertions are about it and digging it out of the last
  interaction at every call site is how the two definitions of "the answer" start
  to disagree.
  """
  @type execution :: %{
          required(:mode) => mode(),
          required(:interactions) => [interaction()],
          required(:final_message) => map() | nil,
          optional(:token_usage) => map(),
          optional(:latency_ms) => non_neg_integer(),
          optional(:state) => map(),
          optional(:middleware) => [String.t()],
          optional(:stubbed_tools) => [String.t()]
        }

  @doc """
  Run `definition` against `input`.

  `input` is a fixture's input map — `messages`, `context`, and for a captured
  fixture `tools`. Options:

    * `:mode` — one of `t:mode/0`, defaulting to `:replay`
    * `:model` — override the definition's model spec
    * `:tool_stubs` — `%{"tool_name" => %{"result" => …}}`, used by `:stubbed`
    * `:middleware` — per-run overrides of the definition's stack
    * `:max_turns` — how many model calls before giving up
    * `:agent_id` — the identity to run under; an experiment always passes a
      scratch one
    * `:on_event` — a function called with `{type, data}` for each thing the
      agent does as it does it: `{:delta, %{"text" => …}}`, `{:thinking, …}`,
      `{:tool_call, %{"name", "call_id", "arguments"}}`,
      `{:tool_result, %{"name", "call_id", "ok?", "result"}}`,
      `{:message, %{"text", "usage"}}` — the shapes `Atelier.Stream.Event`
      documents. An adapter that can stream says so with
      `capabilities().streaming` and asks its model to stream when this is
      given; one that cannot ignores it. `build/2` takes it too, so an agent a
      host executes itself streams the same way.

  An interrupt comes back rather than being answered here: whether to approve a
  tool call is not the runtime's decision.
  """
  @callback run(Definition.t(), input :: map(), opts :: keyword()) ::
              {:ok, execution()} | {:interrupt, execution(), term()} | {:error, term()}

  @doc """
  What this adapter can do, so the builder never offers a mode that then fails.
  `streaming: true` when it honours `:on_event`.
  """
  @callback capabilities() :: %{
              required(:modes) => [mode()],
              required(:interrupts) => boolean(),
              optional(:streaming) => boolean()
            }

  @doc """
  Build the framework's agent from a definition, without running it.

  **Optional, and the point of it is control.** The library assembles agents so
  nobody has to; this is how a host reaches the result anyway — to run it through
  its own supervision, to adjust it, or to use it in production code that has
  nothing to do with the builder.

  Optional because `:replay` needs no agent: an adapter serving only that mode
  implements `run/3` and neither builds an agent nor pretends to.
  """
  @callback build(Definition.t(), opts :: keyword()) :: {:ok, term()} | {:error, term()}

  @doc """
  The middleware this framework ships, for the catalog.

  **Optional.** Middleware is a framework's own idea — one framework's stack of
  wrappers around a turn is another's graph node, and some have no equivalent at
  all — so the list of what exists belongs to the adapter rather than to this
  library. `Atelier.Middleware.Modules` merges what this returns with whatever
  the host registered under `config :atelier, middleware:`.

  Each entry is `{name, module, description, mutates_state?, options}`, where
  `name` is what a definition says and a person reads: `"Summarization"`, not
  the module's full name. An adapter whose framework has no middleware
  concept does not implement this.
  """
  @callback middleware_catalog() :: [
              {String.t(), module(), String.t(), boolean(), [map()]}
            ]

  @doc """
  The framework's chat-model struct for a model spec.

  **Optional.** A model spec — provider, model, temperature — is neutral; what
  a provider becomes is not, and the module a framework wants is a framework's
  own. A host reaching for this is usually calling the model directly, outside
  anything the builder is involved in.
  """
  @callback chat_model(spec :: map(), opts :: keyword()) :: {:ok, term()} | {:error, term()}

  @doc """
  A captured request, back as the framework's own messages and tool definitions.

  **Optional.** What a trace stores is neutral JSON, and turning it back into
  something a framework can run is the adapter's knowledge. `Atelier.Test`
  offers this to a host writing an assertion against a recorded request.
  """
  @callback rebuild_request(request :: map()) :: term()

  @doc """
  The capture middleware entry this adapter records traces through, or nil.

  **Optional.** Capture is one observation point inside a framework's own turn
  loop, so where it hooks in is the adapter's business. `Atelier.Observability`
  asks for it when capture is on, and records nothing when an adapter has no
  answer — which is the honest outcome for an adapter with nowhere to hook.
  """
  @callback capture_middleware(opts :: keyword()) :: {module(), keyword()} | nil

  @optional_callbacks build: 2,
                      middleware_catalog: 0,
                      chat_model: 2,
                      rebuild_request: 1,
                      capture_middleware: 1

  @doc """
  Call an optional callback on the configured runtime, or answer `default`.

  The control plane names no adapter. Every place it needs one to do something
  framework-shaped goes through here, so a host running another framework — or
  none — gets a defined answer instead of a call into a module that is not
  there.
  """
  @spec optional(atom(), [term()], term()) :: term()
  def optional(callback, args, default) do
    runtime = Atelier.Config.runtime()

    if runtime && Atelier.Config.exports?(runtime, callback, length(args)),
      do: apply(runtime, callback, args),
      else: default
  end

  @doc "Every mode the library understands."
  @spec modes() :: [mode()]
  def modes, do: [:replay, :stubbed, :integration]

  @doc "Whether the configured runtime can serve `mode`."
  @spec supports?(mode()) :: boolean()
  def supports?(mode) do
    case Atelier.Config.runtime() do
      nil -> false
      runtime -> mode in Map.get(runtime.capabilities(), :modes, [])
    end
  end

  @doc """
  Build the agent for a definition, or for an agent key, when the runtime can.

  Handed a key, it resolves the definition first — the live version, or with
  `composition:` the version that composition pins — and builds from that. Handed a
  definition, it builds exactly that one, which is what the builder does with
  a draft or a candidate nothing has published. Everything else in `opts` goes
  to the runtime; `:context` fills the prompt's declared variables.

  `{:error, :not_supported}` rather than a crash when the runtime cannot build
  — a host asking for something its adapter does not do deserves an answer,
  not a `FunctionClauseError` from inside the library.
  """
  @spec build(Definition.t() | String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def build(definition_or_key, opts \\ [])

  def build(agent_key, opts) when is_binary(agent_key) do
    {resolve_opts, build_opts} = Keyword.split(opts, [:composition, :fallback])
    build(Atelier.Resolver.resolve(agent_key, resolve_opts), build_opts)
  end

  def build(%Definition{} = definition, opts) do
    # A host executing the agent itself streams through the same sink as a run
    # does: the runtime is handed an emitter, and the host closes the stream
    # with `Atelier.Stream.done/2` when its execution ends.
    opts =
      case Atelier.Stream.resolve(Keyword.get(opts, :stream), nil) do
        nil ->
          opts

        stream ->
          opts
          |> Keyword.put(:on_event, Atelier.Stream.emitter(stream))
          |> Keyword.put(:stream_id, stream)
      end

    case Atelier.Config.runtime() do
      nil ->
        {:error, :no_runtime_configured}

      runtime ->
        if Atelier.Config.exports?(runtime, :build, 2) do
          runtime.build(definition, opts)
        else
          {:error, :not_supported}
        end
    end
  end
end
