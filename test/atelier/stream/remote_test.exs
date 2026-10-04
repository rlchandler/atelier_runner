defmodule Atelier.Stream.RemoteTest do
  @moduledoc """
  A runner's link to the host for streams: what it batches, what it sheds when
  it cannot keep up, and that it never sheds the events a listener waits for.
  With no socket configured, batches go over the runner API.
  """

  use ExUnit.Case, async: false

  alias Atelier.FakeStore
  alias Atelier.Stream
  alias Atelier.Stream.Remote

  setup do
    FakeStore.reset()
    test = self()

    FakeStore.answer(:post_stream_events, fn [events] ->
      send(test, {:batch, events})
      :ok
    end)

    start_supervised!(Atelier.Stream.Counters)
    start_supervised!(Remote)
    :ok
  end

  defp batches(acc \\ []) do
    receive do
      {:batch, events} -> batches(acc ++ events)
    after
      100 -> acc
    end
  end

  test "events emitted in a burst arrive together, in order" do
    for word <- ~w(one two three), do: Stream.emit("s1", :delta, %{"text" => word})
    Stream.emit("s1", :done, %{"status" => "completed"})

    assert_receive {:batch, events}, 500
    assert Enum.map(events, & &1["type"]) == ~w(delta delta delta done)
    assert Enum.map(events, & &1["seq"]) == [0, 1, 2, 3]
  end

  test "past the buffer it sheds the oldest deltas, never what a listener waits for, and says so" do
    Application.put_env(:atelier_runner, :stream_buffer, 5)
    on_exit(fn -> Application.delete_env(:atelier_runner, :stream_buffer) end)

    # The far side is down while the burst arrives.
    FakeStore.answer(:post_stream_events, fn _ -> {:error, :unavailable} end)

    ExUnit.CaptureLog.capture_log(fn ->
      Stream.emit("s2", :node, %{"event" => "started"})
      for n <- 1..10, do: Stream.emit("s2", :delta, %{"text" => "#{n} "})
      Stream.emit("s2", :done, %{"status" => "completed"})
      Process.sleep(80)
    end)

    test = self()

    FakeStore.answer(:post_stream_events, fn [events] ->
      send(test, {:batch, events})
      :ok
    end)

    :ok = Remote.flush()
    events = batches()
    types = Enum.map(events, & &1["type"])

    assert hd(types) == "gap"
    assert hd(events)["data"]["dropped"] > 0
    assert "node" in types
    assert List.last(types) == "done"

    # The deltas that survived are the newest.
    texts = for %{"type" => "delta", "data" => %{"text" => t}} <- events, do: t
    assert List.last(texts) == "10 "
  end

  test "a batch that fails is kept and sent once the far side answers" do
    FakeStore.answer(:post_stream_events, fn _ -> {:error, :unavailable} end)

    ExUnit.CaptureLog.capture_log(fn ->
      Stream.emit("s3", :delta, %{"text" => "kept"})
      Process.sleep(60)
    end)

    test = self()

    FakeStore.answer(:post_stream_events, fn [events] ->
      send(test, {:batch, events})
      :ok
    end)

    assert_receive {:batch, [%{"type" => "delta", "data" => %{"text" => "kept"}}]}, 2_000
  end

  test "a closed stream's numbering starts again" do
    Stream.emit("s4", :delta, %{"text" => "a"})
    Stream.emit("s4", :done, %{"status" => "completed"})
    Stream.emit("s4", :delta, %{"text" => "b"})

    assert [0, 1, 0] == batches() |> Enum.map(& &1["seq"])
  end
end
