defmodule Atelier.Store.HTTP do
  @moduledoc """
  `Atelier.Store` over the runner API of an Atelier somewhere else.

  For a runner in a sandbox — a Fly sprite, a CI box — that cannot reach the
  database. Every read and write is a request to the host's runner API, which
  `atelier_web` serves (`Atelier.Router.atelier_runner_api/1`) by calling
  `Atelier.Store.Ecto` on the far side. So the answers are the database's
  answers, decided there.

      config :atelier_runner,
        store:
          {Atelier.Store.HTTP,
           base_url: "http://myapp.internal:4000/atelier/api/runner",
           key: System.fetch_env!("ATELIER_RUNNER_KEY")}

  ## Options

    * `:base_url` — where the runner API is mounted. Required.
    * `:key` — a key the far side lists in `config :atelier, runner_keys:`.
      Required.
    * `:receive_timeout` — per request, in milliseconds. 30 seconds.
    * `:retries` — how many times a request that can safely be repeated is
      retried after a network failure or a 5xx. 3.
    * `:allow_insecure` — permit a plain `http://` URL to a host that is not
      private. Off: a key sent unencrypted across the internet is refused at
      boot, not discovered later. Fly's private addresses (`*.internal`,
      `*.flycast`) and localhost are allowed without it.
    * `:req_options` — anything else for `Req`, merged last. For tests, and for
      a host that needs a proxy.

  ## What is retried

  A request is repeated only where repeating it cannot do something twice.
  Reads are. Recording a run is a `PUT` to the run's own id. A claim carries an
  id chosen here, so the far side answers a repeat with the claim it already
  made. Trace events are idempotent on `(trace_id, seq)`, a test run on its id,
  a file on its digest. Two things are not: an update to a run — a lost answer
  to one that landed would be retried as stale — and counting dropped events.
  Those fail as `{:error, :unavailable}` and the caller decides.

  ## What is cached

  A definition, a composition version and the observability switches are
  revalidated with `If-None-Match`, so an unchanged answer is a 304 with no
  body. What the far side marks immutable — a pinned agent version, a published
  composition version — is kept without asking again.

  Every request emits `[:atelier_runner, :store, :request]` telemetry with its
  duration, so a host can see the cost of the network between it and its
  database.
  """

  @behaviour Atelier.Store

  alias Atelier.Config
  alias Atelier.Schema.CompositionVersion
  alias Atelier.Schema.Fixture
  alias Atelier.Schema.Run
  alias Atelier.Schema.TestResult
  alias Atelier.Schema.TestRun
  alias Atelier.Schema.ToolContract
  alias Atelier.Store.HTTP.Cache
  alias Atelier.Store.Wire

  require Logger

  @impl true
  def local?, do: false

  @doc """
  Check, at boot, that the far side speaks this wire format and that the URL is
  one a key may be sent to. Raises on either; a far side that does not answer
  is logged and allowed, because a sandbox starting before its host should not
  crash-loop.
  """
  @spec check!() :: :ok
  def check! do
    check_url!()
    check_wire!()
  end

  @doc "The URL half of `check!/0`: refuses a key over plain HTTP to a public host. No I/O."
  @spec check_url!() :: :ok
  def check_url!, do: insecure!()

  @doc "The wire half of `check!/0`: asks the far side what it speaks."
  @spec check_wire!() :: :ok
  def check_wire! do
    case request(:get, "/v1/describe", retries: 0) do
      {:ok, %{"wire_format" => version}} when version == unquote(Wire.version()) ->
        :ok

      {:ok, %{"wire_format" => version}} ->
        raise ArgumentError,
              "the runner API speaks wire format #{inspect(version)} and this runner " <>
                "speaks #{Wire.version()}; upgrade whichever is behind"

      {:error, reason} ->
        Logger.warning("[atelier] runner API not reachable at boot: #{inspect(reason)}")
        :ok
    end
  end

  ## Definitions ---------------------------------------------------------------

  @impl true
  def live_definition(agent_key) do
    with {:ok, body} <- cached_get("/v1/agents/#{seg(agent_key)}/definition") do
      Wire.definition(body["definition"])
    end
  end

  @impl true
  def version_definition(agent_key, version) do
    with {:ok, body} <-
           cached_get("/v1/agents/#{seg(agent_key)}/versions/#{version}") do
      Wire.definition(body["definition"])
    end
  end

  @impl true
  def node_definition(composition_key, agent_key) do
    path = "/v1/compositions/#{seg(composition_key)}/nodes/#{seg(agent_key)}/definition"

    with {:ok, body} <- request(:get, path) do
      Wire.definition(body["definition"])
    end
  end

  ## Compositions --------------------------------------------------------------

  @impl true
  def composition_version(id) do
    with {:ok, body} <- cached_get("/v1/composition_versions/#{seg(id)}") do
      {:ok, Wire.record(CompositionVersion, body["composition_version"])}
    end
  end

  @impl true
  def active_composition_version(key) do
    with {:ok, body} <- request(:get, "/v1/compositions/#{seg(key)}/active") do
      {:ok, Wire.record(CompositionVersion, body["composition_version"])}
    end
  end

  ## Runs ----------------------------------------------------------------------

  @impl true
  def get_run(id) do
    with {:ok, body} <- request(:get, "/v1/runs/#{seg(id)}") do
      {:ok, Wire.record(Run, body["run"])}
    end
  end

  @impl true
  def record_run(attrs) do
    attrs = Map.new(attrs)
    id = attrs[:id] || Ecto.UUID.generate()
    body = %{"attrs" => Wire.encode_attrs(Map.delete(attrs, :id))}

    with {:ok, body} <- request(:put, "/v1/runs/#{seg(id)}", json: body) do
      {:ok, Wire.record(Run, body["run"])}
    end
  end

  @impl true
  def update_run(%Run{id: id, lock_version: version}, attrs) do
    body = %{"attrs" => Wire.encode_attrs(attrs)}

    with {:ok, body} <-
           request(:patch, "/v1/runs/#{seg(id)}",
             json: body,
             headers: [{"if-match", to_string(version || 1)}],
             retries: 0
           ) do
      {:ok, Wire.record(Run, body["run"])}
    end
  end

  @impl true
  def claim_node(%Run{id: id}, claim) do
    claim = Map.new(claim)
    # Chosen here, so a claim retried after a lost answer is answered with the
    # claim that landed rather than `:taken` by itself.
    claim = Map.put_new_lazy(claim, :id, &Ecto.UUID.generate/0)

    case request(:post, "/v1/runs/#{seg(id)}/claims", json: Wire.encode(claim), idempotent: true) do
      {:ok, body} -> {:ok, Wire.record(Run, body["run"])}
      {:error, :taken} -> :taken
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def node_runs(run_id) do
    with {:ok, body} <- request(:get, "/v1/runs/#{seg(run_id)}/nodes") do
      {:ok, Wire.records(Run, body["runs"])}
    end
  end

  ## Inputs and the catalog ---------------------------------------------------

  @impl true
  def get_fixture(id) do
    with {:ok, body} <- request(:get, "/v1/fixtures/#{seg(id)}") do
      {:ok, Wire.record(Fixture, body["fixture"])}
    end
  end

  @impl true
  def tool_contracts([]), do: {:ok, []}

  def tool_contracts(names) do
    with {:ok, body} <-
           request(:get, "/v1/tools/contracts", params: [names: Enum.join(names, ",")]) do
      {:ok, Wire.records(ToolContract, body["contracts"])}
    end
  end

  ## Traces --------------------------------------------------------------------

  @impl true
  def write_trace_events(events) do
    body = %{"events" => Enum.map(events, &Wire.encode/1)}

    with {:ok, body} <- request(:post, "/v1/traces/events", json: body, idempotent: true) do
      {:ok, body["written"]}
    end
  end

  @impl true
  def next_trace_seq(trace_id) do
    with {:ok, body} <- request(:get, "/v1/traces/#{seg(trace_id)}/next_seq") do
      {:ok, body["seq"]}
    end
  end

  @impl true
  def record_trace_drops(trace_id, count) do
    case request(:post, "/v1/traces/#{seg(trace_id)}/drops",
           json: %{"count" => count},
           retries: 0
         ) do
      {:ok, _body} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  ## Switches ------------------------------------------------------------------

  @impl true
  def observability_overrides do
    with {:ok, body} <- cached_get("/v1/observability") do
      {:ok, body["overrides"] || %{}}
    end
  end

  ## Streams -------------------------------------------------------------------

  @doc """
  Send a batch of stream events to the host over the runner API — the way
  `Atelier.Stream.Remote` sends them when there is no channel. Not repeated on
  failure: a stream is best effort, and the caller keeps the batch and tries
  again later.
  """
  @spec post_stream_events([map()]) :: :ok | {:error, term()}
  def post_stream_events(events) do
    case request(:post, "/v1/streams/events", json: %{"events" => events}, retries: 0) do
      {:ok, _body} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  ## Files ---------------------------------------------------------------------

  @impl true
  def put_file(path, content, meta) do
    meta = Map.new(meta)

    params =
      [path: path, trace_id: meta[:trace_id], run_id: meta[:run_id]]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    with {:ok, body} <-
           request(:put, "/v1/files",
             params: params,
             body: content,
             headers: [{"content-type", meta[:content_type] || "application/octet-stream"}]
           ) do
      {:ok, Map.new(body["file"] || %{}, fn {k, v} -> {String.to_existing_atom(k), v} end)}
    end
  end

  ## Suites --------------------------------------------------------------------

  @impl true
  def suite_subjects do
    with {:ok, body} <- request(:get, "/v1/suites") do
      {:ok, body["subjects"] |> List.wrap() |> Enum.map(&Wire.subject/1)}
    end
  end

  @impl true
  def suite_manifest(:tools), do: manifest_at("/v1/suites/tools")

  def suite_manifest(%Atelier.Subject{kind: kind, id: id}),
    do: manifest_at("/v1/suites/#{kind}/#{seg(id)}")

  defp manifest_at(path) do
    with {:ok, body} <- request(:get, path) do
      Wire.manifest(body["manifest"])
    end
  end

  @impl true
  def record_test_run(attrs, results) do
    attrs = Map.new(attrs)
    attrs = Map.put_new_lazy(attrs, :id, &Ecto.UUID.generate/0)

    body = %{
      "attrs" => Wire.encode_attrs(attrs),
      "results" => Enum.map(results, &Wire.encode_attrs/1)
    }

    with {:ok, body} <- request(:post, "/v1/test_runs", json: body, idempotent: true) do
      {:ok, Wire.record(TestRun, body["test_run"]), Wire.records(TestResult, body["results"])}
    end
  end

  ## The request -----------------------------------------------------------------

  # What the far side marked immutable — a pinned agent version, a published
  # composition version — is never asked for twice. Everything else cached is
  # asked again with the ETag of what is held, and a 304 means "still that". A
  # failed request is answered with the error, not the cache: the resolver
  # decides what a stale answer is worth, not this.
  defp cached_get(path) do
    case Cache.get(path) do
      {:ok, _etag, body, true} ->
        {:ok, body}

      {:ok, etag, body, false} ->
        case request(:get, path, headers: [{"if-none-match", etag}], raw: true) do
          {:ok, 304, _headers, _body} -> {:ok, body}
          {:ok, 200, headers, fresh} -> remember(path, headers, fresh)
          {:error, reason} -> {:error, reason}
        end

      :miss ->
        case request(:get, path, raw: true) do
          {:ok, 200, headers, fresh} -> remember(path, headers, fresh)
          {:ok, 304, _headers, _body} -> {:error, :unexpected_not_modified}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp remember(path, headers, body) do
    immutable? = Enum.any?(headers["cache-control"] || [], &String.contains?(&1, "immutable"))

    case headers["etag"] do
      [etag | _] -> Cache.put(path, etag, body, immutable?)
      _ -> :ok
    end

    {:ok, body}
  end

  defp request(method, path, opts \\ []) do
    store_opts = Config.store_opts()
    started = System.monotonic_time()
    {raw?, opts} = Keyword.pop(opts, :raw, false)
    {idempotent?, opts} = Keyword.pop(opts, :idempotent, false)
    {retries, opts} = Keyword.pop(opts, :retries, Keyword.get(store_opts, :retries, 3))

    req =
      Req.new(
        method: method,
        base_url: base_url!(store_opts),
        url: path,
        auth: {:bearer, key!(store_opts)},
        receive_timeout: Keyword.get(store_opts, :receive_timeout, 30_000),
        retry: retry_policy(method, idempotent?),
        max_retries: retries,
        retry_log_level: :warning
      )
      |> Req.merge(opts)
      |> Req.merge(Keyword.get(store_opts, :req_options, []))

    result = safely(req)
    telemetry(method, path, started, result)
    respond(result, raw?)
  end

  # A request that raises — a misconfigured plug, a decoder choking on a body —
  # is a far side this runner cannot use right now, which is what
  # `:unavailable` already says. Raising out of a store call would take the
  # agent down with it.
  defp safely(req) do
    Req.request(req)
  rescue
    error -> {:error, error}
  end

  # Reads, and writes that name what they write, may be repeated. See "What is
  # retried".
  defp retry_policy(method, idempotent?) do
    if method in [:get, :head, :put] or idempotent?, do: :transient, else: false
  end

  defp respond({:ok, %Req.Response{status: status, headers: headers, body: body}}, true)
       when status in [200, 304],
       do: {:ok, status, headers, body}

  defp respond({:ok, %Req.Response{status: status, body: body}}, _raw?)
       when status in 200..299,
       do: {:ok, body}

  defp respond({:ok, %Req.Response{status: status, body: body}}, _raw?),
    do: {:error, error_for(status, body)}

  defp respond({:error, exception}, _raw?) do
    Logger.warning("[atelier] runner API unreachable: #{Exception.message(exception)}")
    {:error, :unavailable}
  end

  defp error_for(404, _body), do: :not_found
  defp error_for(409, _body), do: :taken
  defp error_for(412, _body), do: :stale
  defp error_for(status, body) when status in [401, 403], do: {:unauthorized, message(body)}
  defp error_for(413, body), do: {:too_large, message(body)}
  defp error_for(422, body), do: {:invalid, message(body)}
  defp error_for(status, _body) when status >= 500, do: :unavailable
  defp error_for(status, body), do: {:http, status, message(body)}

  defp message(%{"error" => %{"message" => message}}), do: message
  defp message(body), do: inspect(body)

  defp telemetry(method, path, started, result) do
    status =
      case result do
        {:ok, %Req.Response{status: status}} -> status
        {:error, _} -> nil
      end

    :telemetry.execute(
      [:atelier_runner, :store, :request],
      %{duration: System.monotonic_time() - started},
      %{method: method, path: path, status: status}
    )
  end

  defp base_url!(opts) do
    Keyword.get(opts, :base_url) ||
      raise ArgumentError, "Atelier.Store.HTTP needs :base_url — where the runner API is mounted"
  end

  defp key!(opts) do
    Keyword.get(opts, :key) ||
      raise ArgumentError, "Atelier.Store.HTTP needs :key — one of the far side's runner_keys"
  end

  # Plain HTTP only where the network is private, unless the host says so.
  defp insecure! do
    opts = Config.store_opts()
    uri = URI.parse(base_url!(opts))

    private? =
      uri.host in ["localhost", "127.0.0.1", "::1"] or
        String.ends_with?(uri.host || "", [".internal", ".flycast"])

    if uri.scheme == "http" and not private? and not Keyword.get(opts, :allow_insecure, false) do
      raise ArgumentError,
            "Atelier.Store.HTTP will not send its key over plain HTTP to #{uri.host}; " <>
              "use https, a private address, or allow_insecure: true"
    end

    :ok
  end

  defp seg(value), do: URI.encode(to_string(value), &URI.char_unreserved?/1)
end
