defmodule Atelier.Test.StoreConformance do
  @moduledoc """
  The tests every `Atelier.Store` has to pass, as a suite a store can `use`.

  Two stores answer the same questions — the host's database in-process, and the
  runner API across a network — and the engine cannot tell which it has. That is
  only true if they agree, so this is where they are made to: the same calls,
  the same answers, including the ones that only matter under concurrency.

      defmodule MyStore.ConformanceTest do
        use Atelier.Test.DataCase, async: false
        use Atelier.Test.StoreConformance,
          store: Atelier.Store.HTTP,
          world: &Atelier.Test.StoreWorld.build/0
      end

  `:world` builds what the tests read, against the database the store ends up
  at, and answers the map `Atelier.Test.StoreWorld.build/0` documents. It runs
  before the store under test is configured, so it writes the ordinary way.

  ## What it asserts

    * definitions: live, a pinned version, a composition's pin; unknown is
      `:not_found`
    * compositions and fixtures by id and key; a malformed id is `:not_found`
    * a recorded run gets the next `seq`; recording the same id twice is one row;
      a repeat of a definition and input is labelled a sample
    * a write from a stale copy is `{:error, :stale}` and changes nothing
    * a node is claimed once: a second claim is `:taken`, and of many claimants
      racing for one node exactly one wins
    * trace events are idempotent on `(trace_id, seq)`
    * a file stored twice is one file
    * a suite manifest carries its cases and their fixtures; a test run recorded
      twice under one id is one test run
    * two drivers on one composition run, at once, run each node once and lose
      nothing — tagged `:postgres`, the one database that promise is made on

  Test support. A host has no reason to use it.
  """

  @doc false
  defmacro __using__(opts) do
    store = Keyword.fetch!(opts, :store)
    world = Keyword.fetch!(opts, :world)

    quote do
      alias Atelier.Schema.Run
      alias Atelier.Store
      alias Atelier.Subject

      @conformance_store unquote(store)

      setup do
        world = unquote(world).()
        previous = Application.get_env(:atelier, :store)
        Application.put_env(:atelier, :store, @conformance_store)

        on_exit(fn ->
          if previous,
            do: Application.put_env(:atelier, :store, previous),
            else: Application.delete_env(:atelier, :store)
        end)

        %{world: world}
      end

      describe "#{inspect(@conformance_store)} — definitions" do
        test "the live one, a pinned version, and a composition's pin", %{world: w} do
          assert {:ok, %Atelier.Definition{agent_key: key}} = Store.live_definition(w.agent_key)
          assert key == w.agent_key

          assert {:ok, %Atelier.Definition{}} =
                   Store.version_definition(w.agent_key, w.agent_version)

          assert {:ok, %Atelier.Definition{}} =
                   Store.node_definition(w.composition_key, w.agent_key)
        end

        test "what is not there is :not_found", %{world: w} do
          assert {:error, :not_found} = Store.live_definition("no-such-agent")
          assert {:error, :not_found} = Store.version_definition(w.agent_key, 9_999)
          assert {:error, :not_found} = Store.node_definition("no-such-composition", w.agent_key)
        end
      end

      describe "#{inspect(@conformance_store)} — compositions, fixtures, contracts" do
        test "by id and by key", %{world: w} do
          assert {:ok, version} = Store.composition_version(w.composition_version_id)
          assert version.id == w.composition_version_id
          assert is_map(version.topology)

          assert {:ok, active} = Store.active_composition_version(w.composition_key)
          assert active.id == w.composition_version_id

          assert {:ok, fixture} = Store.get_fixture(w.fixture_id)
          assert fixture.id == w.fixture_id
        end

        test "a malformed or unknown id is :not_found" do
          assert {:error, :not_found} = Store.composition_version("not-a-uuid")
          assert {:error, :not_found} = Store.composition_version(Ecto.UUID.generate())
          assert {:error, :not_found} = Store.active_composition_version("no-such-composition")
          assert {:error, :not_found} = Store.get_fixture(Ecto.UUID.generate())
          assert {:error, :not_found} = Store.get_run(Ecto.UUID.generate())
        end

        test "contracts for the names the catalog has", %{world: w} do
          assert {:ok, contracts} = Store.tool_contracts([w.tool_name, "no_such_tool"])
          assert Enum.map(contracts, & &1.name) == [w.tool_name]
        end
      end

      describe "#{inspect(@conformance_store)} — runs" do
        test "a new run gets the next seq; the same id twice is one run", %{world: w} do
          id = Ecto.UUID.generate()
          attrs = run_attrs(w, %{id: id, definition_hash: "h-#{id}"})

          assert {:ok, first} = Store.record_run(attrs)
          assert first.id == id
          assert is_integer(first.seq)

          assert {:ok, again} = Store.record_run(Map.put(attrs, :status, "completed"))
          assert again.id == id
          assert again.seq == first.seq
          assert again.status == "completed"

          assert {:ok, other} = Store.record_run(run_attrs(w, %{definition_hash: "h-#{id}"}))
          assert other.seq > first.seq
        end

        test "a repeat of one definition and input is a sample", %{world: w} do
          hash = "sample-#{System.unique_integer([:positive])}"

          assert {:ok, %{label: "run"}} = Store.record_run(run_attrs(w, %{definition_hash: hash}))

          assert {:ok, %{label: "sample 2"}} =
                   Store.record_run(run_attrs(w, %{definition_hash: hash}))

          assert {:ok, %{label: "named"}} =
                   Store.record_run(run_attrs(w, %{definition_hash: hash, label: "named"}))
        end

        test "a write from a stale copy is refused and changes nothing", %{world: w} do
          {:ok, run} = Store.record_run(run_attrs(w, %{}))

          assert {:ok, updated} = Store.update_run(run, %{error: "first"})
          assert updated.lock_version > run.lock_version

          assert {:error, :stale} = Store.update_run(run, %{error: "second"})
          assert {:ok, %{error: "first"}} = Store.get_run(run.id)

          assert {:ok, %{error: "third"}} = Store.update_run(updated, %{error: "third"})
        end
      end

      describe "#{inspect(@conformance_store)} — claiming" do
        test "a node is claimed once", %{world: w} do
          {:ok, run} = start_run(w)
          claim = %{node_id: "a", label: "A", predecessors: [], mode: "replay"}

          assert {:ok, claimed} = Store.claim_node(run, claim)
          assert claimed.parent_run_id == run.id
          assert claimed.node_id == "a"
          assert claimed.iteration == 1
          assert claimed.status == "running"
          assert claimed.label == "A"

          assert :taken = Store.claim_node(run, claim)
          assert {:ok, [%{id: id}]} = Store.node_runs(run.id)
          assert id == claimed.id
        end

        test "of many claimants racing for one node, one wins", %{world: w} do
          {:ok, run} = start_run(w)
          owner = self()
          claim = %{node_id: "raced", label: nil, predecessors: [], mode: "replay"}

          outcomes =
            1..8
            |> Task.async_stream(
              fn _ ->
                Store.allow(owner, self())
                Store.claim_node(run, claim)
              end,
              max_concurrency: 8
            )
            |> Enum.map(fn {:ok, outcome} -> outcome end)

          assert Enum.count(outcomes, &match?({:ok, _}, &1)) == 1
          assert Enum.count(outcomes, &(&1 == :taken)) == 7
        end

        test "a node the stored run completed is taken, whatever the caller holds", %{world: w} do
          {:ok, run} = start_run(w)

          {:ok, _} =
            Store.update_run(run, %{execution: Map.put(run.execution, "completed", %{"a" => 1})})

          assert :taken =
                   Store.claim_node(run, %{node_id: "a", label: nil, predecessors: [], mode: nil})
        end

        test "a later visit is numbered after the settled ones, and names its predecessors",
             %{world: w} do
          {:ok, run} = start_run(w)
          plain = %{label: nil, predecessors: [], mode: nil}

          {:ok, a} = Store.claim_node(run, Map.put(plain, :node_id, "a"))
          {:ok, _} = Store.update_run(a, %{status: "error"})
          {:ok, again} = Store.claim_node(run, Map.put(plain, :node_id, "a"))
          assert again.iteration == 2
          assert again.label == "a (visit 2)"

          {:ok, b} =
            Store.claim_node(run, %{plain | predecessors: ["a"]} |> Map.put(:node_id, "b"))

          assert Enum.sort(b.predecessor_run_ids) == Enum.sort([a.id, again.id])
        end
      end

      describe "#{inspect(@conformance_store)} — traces" do
        test "events are idempotent on trace and seq", %{world: _w} do
          trace_id = Ecto.UUID.generate()

          events = [
            %{
              trace_id: trace_id,
              seq: 0,
              type: "trace_started",
              payload: %{"trace" => %{"agent_id" => "conformance", "kind" => "chat"}}
            },
            %{
              trace_id: trace_id,
              seq: 1,
              type: "llm_message",
              payload: %{"message" => %{"role" => "assistant", "content" => "hi"}}
            }
          ]

          assert {:ok, 2} = Store.write_trace_events(events)
          assert {:ok, 0} = Store.write_trace_events(events)
          assert {:ok, 2} = Store.next_trace_seq(trace_id)
          assert :ok = Store.record_trace_drops(trace_id, 3)
        end

        test "an event no schema accepts is an error, not a crash" do
          bad = [%{trace_id: Ecto.UUID.generate(), seq: 0, type: "not_a_type", payload: %{}}]
          assert {:error, _reason} = Store.write_trace_events(bad)
        end

        test "the overridden switches" do
          assert {:ok, overrides} = Store.observability_overrides()
          assert is_map(overrides)
        end
      end

      describe "#{inspect(@conformance_store)} — files" do
        test "a file stored twice is one file" do
          trace_id = Ecto.UUID.generate()
          meta = %{trace_id: trace_id, content_type: "text/plain"}

          assert {:ok, first} = Store.put_file("/work/main.tf", "resource {}", meta)
          assert {:ok, again} = Store.put_file("/work/main.tf", "resource {}", meta)
          assert first[:id] == again[:id]
          assert first[:size] == byte_size("resource {}")
        end
      end

      describe "#{inspect(@conformance_store)} — suites" do
        test "the subjects with cases, and a manifest of one", %{world: w} do
          assert {:ok, subjects} = Store.suite_subjects()
          assert Enum.any?(subjects, &Subject.same?(&1, w.suite_subject))

          assert {:ok, manifest} = Store.suite_manifest(w.suite_subject)
          assert manifest.cases != []

          for test_case <- manifest.cases, test_case.fixture_id do
            assert Map.has_key?(manifest.fixtures, test_case.fixture_id)
          end

          assert manifest.revision_id
          assert manifest.live
        end

        test "every tool case at once", %{world: _w} do
          assert {:ok, %{subject: :tools, cases: cases}} = Store.suite_manifest(:tools)
          assert Enum.all?(cases, &(&1.subject == "tool"))
        end

        test "a test run recorded twice under one id is one test run", %{world: w} do
          {:ok, manifest} = Store.suite_manifest(w.suite_subject)
          [test_case | _] = manifest.cases
          id = Ecto.UUID.generate()

          attrs =
            w.suite_subject
            |> Subject.columns()
            |> Map.merge(%{id: id, total: 1, passed: 1, selection: [test_case.id]})

          results = [
            %{
              test_case_id: test_case.id,
              outcome: "pass",
              samples_run: 1,
              samples_passed: 1,
              assertion_results: [],
              run_ids: [],
              required: true
            }
          ]

          assert {:ok, test_run, [result]} = Store.record_test_run(attrs, results)
          assert test_run.id == id
          assert result.test_case_id == test_case.id

          assert {:ok, again, [again_result]} = Store.record_test_run(attrs, results)
          assert again.id == id
          assert again_result.id == result.id
        end
      end

      describe "#{inspect(@conformance_store)} — two drivers" do
        # A promise Atelier makes on Postgres only: on SQLite the writes of two
        # drivers would take turns, and one driver per run is what is promised.
        @tag :postgres
        test "on one fan-out run, at once, run each node once", %{world: w} do
          {:ok, version} = Store.composition_version(w.composition_version_id)
          {:ok, run} = Atelier.Engine.start(version, %{"topic" => "otters"})
          owner = self()

          results =
            1..2
            |> Task.async_stream(
              fn _ ->
                Store.allow(owner, self())
                Atelier.Engine.drive(run)
              end,
              timeout: 60_000
            )
            |> Enum.map(fn {:ok, result} -> result end)

          assert Enum.all?(results, &match?({:ok, _}, &1))

          {:ok, final} = Store.get_run(run.id)
          assert final.status == "completed"

          {:ok, node_runs} = Store.node_runs(run.id)
          completed = Enum.filter(node_runs, &(&1.status == "completed"))
          ids = Enum.map(completed, & &1.node_id)

          # Every node once — none run twice, none lost to a write that lost.
          assert Enum.sort(ids) == Enum.sort(Enum.uniq(ids))
          assert Enum.sort(Map.keys(final.execution["completed"])) == Enum.sort(ids)
          assert length(ids) == w.composition_node_count
        end
      end

      defp run_attrs(w, extra) do
        w.run_subject
        |> Subject.columns()
        |> Map.merge(%{status: "running", request: %{}, mode: "replay"})
        |> Map.merge(extra)
      end

      defp start_run(w) do
        {:ok, version} = Store.composition_version(w.composition_version_id)
        Atelier.Engine.start(version, %{"topic" => "otters"})
      end
    end
  end
end
