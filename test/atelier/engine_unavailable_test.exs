defmodule Atelier.EngineUnavailableTest do
  @moduledoc """
  A runner whose far side stops answering mid-run stops where it is and says
  why — it does not record half a node, and it does not loop.
  """

  use ExUnit.Case, async: false

  alias Atelier.FakeStore
  alias Atelier.Schema.CompositionVersion
  alias Atelier.Schema.Run

  setup do
    FakeStore.reset()

    version = %CompositionVersion{
      id: Ecto.UUID.generate(),
      composition_id: Ecto.UUID.generate(),
      version: 1,
      pattern: "graph",
      topology: %{
        "nodes" => [%{"id" => "a", "agent_key" => "x", "reads" => [], "writes" => ["out"]}],
        "edges" => []
      }
    }

    run = %Run{
      id: Ecto.UUID.generate(),
      subject: "composition",
      composition_id: version.composition_id,
      status: "running",
      lock_version: 1,
      execution: %{"composition_version_id" => version.id, "mode" => "replay", "state" => %{}}
    }

    FakeStore.answer(:composition_version, fn [_id] -> {:ok, version} end)
    FakeStore.answer(:node_runs, fn [_id] -> {:ok, []} end)
    FakeStore.answer(:get_run, fn [_id] -> {:ok, run} end)

    %{run: run}
  end

  test "a claim the far side cannot answer, and a failure it cannot record, end the drive",
       %{run: run} do
    # Nothing answers `claim_node` or `update_run`: the default is :unavailable.
    assert {:error, :unavailable} = Atelier.Engine.drive(run)

    refute Enum.any?(FakeStore.calls(), &match?({:record_run, _}, &1))
  end

  test "the run is left as stored — nothing was written", %{run: run} do
    Atelier.Engine.drive(run)

    writes =
      Enum.filter(FakeStore.calls(), fn {name, _} -> name in [:update_run, :record_run] end)

    assert Enum.all?(writes, fn {name, _} -> name == :update_run end)
  end
end
