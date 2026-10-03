defmodule Atelier.Files.UploaderTest do
  @moduledoc """
  A file a tool wrote in a sandbox reaches the far side, under the trace and run
  it was written in — read from the disk when the host's `read/1` can, and from
  what the call was asked to write when it cannot.
  """

  use ExUnit.Case, async: false

  alias Atelier.FakeStore
  alias Atelier.Files.Uploader

  defmodule HostFiles do
    @behaviour Atelier.Files

    @impl true
    def written("write_file", args, _result),
      do: [%{path: args["path"], content: args["content"]}]

    def written(_tool, _args, _result), do: []

    @impl true
    def read("/disk/" <> _ = path), do: {:ok, "on disk: " <> path}
    def read(_path), do: {:error, :denied}
  end

  setup do
    FakeStore.reset()

    FakeStore.answer(:put_file, fn [path, content, meta] ->
      {:ok, %{path: path, size: byte_size(content), meta: meta}}
    end)

    Application.put_env(:atelier_runner, :files, HostFiles)
    on_exit(fn -> Application.delete_env(:atelier_runner, :files) end)

    start_supervised!(Uploader)
    :ok
  end

  defp event(trace_id, type, payload), do: %{trace_id: trace_id, type: type, payload: payload}

  test "a tool call and its result upload the file the host says was written" do
    trace = Ecto.UUID.generate()
    run = Ecto.UUID.generate()

    Uploader.observe(event(trace, "trace_started", %{"trace" => %{"node_run_id" => run}}))

    Uploader.observe(
      event(trace, "tool_call", %{
        "name" => "write_file",
        "call_id" => "c1",
        "arguments" => %{"path" => "/disk/main.tf", "content" => "asked for"}
      })
    )

    Uploader.observe(
      event(trace, "tool_result", %{"name" => "write_file", "call_id" => "c1", "result" => "ok"})
    )

    Uploader.flush()

    assert [{:put_file, ["/disk/main.tf", "on disk: /disk/main.tf", meta]}] = FakeStore.calls()
    assert meta.trace_id == trace
    assert meta.run_id == run
  end

  test "what the call was asked to write, when the disk will not say" do
    trace = Ecto.UUID.generate()

    Uploader.observe(
      event(trace, "tool_call", %{
        "name" => "write_file",
        "call_id" => "c1",
        "arguments" => %{"path" => "/elsewhere/x.txt", "content" => "asked for"}
      })
    )

    Uploader.observe(event(trace, "tool_result", %{"name" => "write_file", "call_id" => "c1"}))
    Uploader.flush()

    assert [{:put_file, ["/elsewhere/x.txt", "asked for", _meta]}] = FakeStore.calls()
  end

  test "a tool that writes nothing uploads nothing" do
    trace = Ecto.UUID.generate()

    Uploader.observe(
      event(trace, "tool_call", %{"name" => "search", "call_id" => "c1", "arguments" => %{}})
    )

    Uploader.observe(event(trace, "tool_result", %{"name" => "search", "call_id" => "c1"}))
    Uploader.flush()

    assert FakeStore.calls() == []
  end
end
