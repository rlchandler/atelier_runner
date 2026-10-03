defmodule Atelier.Store.Wire do
  @moduledoc """
  What crosses the runner API, both ways, in one place.

  The HTTP store encodes a call and decodes the answer; the runner API in
  `atelier_web` decodes the call and encodes the answer. Both ends use this
  module, so a field cannot be spelled one way going out and another coming
  back.

  The shapes are plain JSON:

    * a **record** — a run, a composition version, a fixture, a contract, a case,
      a test run, a result — is its schema's fields, by name, and is read back
      with `Ecto.embedded_load/3`, so a timestamp is a timestamp again and an id
      is an id;
    * a **definition** is `Atelier.Definition.to_map/1`, the format transfer
      and bundles already use;
    * a **subject** is `%{"kind", "id", "key"}`;
    * **attributes** sent to be written are decoded against the schema they are
      for, and only that schema's fields become atoms — a body cannot mint atoms.

  `version/0` is the wire format. The runner checks it against the far side's at
  boot (`GET /v1/describe`) so a skew between the two is a refusal to start
  rather than a confusing failure mid-run.

  Internal. The public API is `Atelier.Runner`.
  """

  alias Atelier.Definition
  alias Atelier.Schema.CompositionVersion
  alias Atelier.Schema.Fixture
  alias Atelier.Schema.TestCase
  alias Atelier.Schema.ToolContract
  alias Atelier.Subject

  @version 1

  @doc "The wire format version this build speaks."
  @spec version() :: pos_integer()
  def version, do: @version

  ## Encoding -------------------------------------------------------------------

  @doc "A value as JSON-ready data."
  @spec encode(term()) :: term()
  def encode(nil), do: nil
  def encode(%Definition{} = definition), do: Definition.to_map(definition)

  def encode(%Subject{kind: kind, id: id, key: key}),
    do: %{"kind" => to_string(kind), "id" => id, "key" => key}

  def encode(%DateTime{} = at), do: at
  def encode(%NaiveDateTime{} = at), do: at

  def encode(%module{__meta__: _} = record) do
    record
    |> Map.take(module.__schema__(:fields))
    |> Map.new(fn {field, value} -> {to_string(field), value} end)
  end

  def encode(list) when is_list(list), do: Enum.map(list, &encode/1)

  def encode(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), encode_value(v)} end)

  def encode(atom) when is_atom(atom) and not is_boolean(atom), do: to_string(atom)
  def encode(other), do: other

  # Inside a plain map, a keyword list is a map on the wire — the only place one
  # appears is a switch like `only_correlation: [conversation_id: [...]]`.
  defp encode_value(value) when is_list(value) do
    if value != [] and Keyword.keyword?(value),
      do: Map.new(value, fn {k, v} -> {to_string(k), encode_value(v)} end),
      else: Enum.map(value, &encode_value/1)
  end

  defp encode_value(value), do: encode(value)

  @doc """
  Attributes to be written, as JSON-ready data. Atom keys become strings;
  `nil` values are kept, because "set this to nil" is a write.
  """
  @spec encode_attrs(map()) :: map()
  def encode_attrs(attrs), do: attrs |> Map.new() |> encode()

  @doc "A suite manifest as JSON-ready data."
  @spec encode_manifest(map()) :: map()
  def encode_manifest(manifest) do
    %{
      "subject" => if(manifest.subject == :tools, do: "tools", else: encode(manifest.subject)),
      "cases" => encode(manifest.cases),
      "fixtures" => Map.new(manifest.fixtures, fn {id, fixture} -> {id, encode(fixture)} end),
      "revision_id" => manifest.revision_id,
      "live" => encode_live(manifest.live),
      "live_version_id" => manifest.live_version_id
    }
  end

  defp encode_live(nil), do: nil
  defp encode_live(%Definition{} = d), do: %{"type" => "definition", "value" => encode(d)}

  defp encode_live(%CompositionVersion{} = v),
    do: %{"type" => "composition_version", "value" => encode(v)}

  defp encode_live(%ToolContract{} = c), do: %{"type" => "tool_contract", "value" => encode(c)}

  ## Decoding -------------------------------------------------------------------

  @doc "A record of `module`, from what `encode/1` produced."
  @spec record(module(), map() | nil) :: struct() | nil
  def record(_module, nil), do: nil
  def record(module, data) when is_map(data), do: Ecto.embedded_load(module, data, :json)

  @doc "Several records of `module`."
  @spec records(module(), [map()] | nil) :: [struct()]
  def records(module, list) when is_list(list), do: Enum.map(list, &record(module, &1))
  def records(_module, nil), do: []

  @doc "A definition, from `Atelier.Definition.to_map/1`'s shape."
  @spec definition(map()) :: {:ok, Definition.t()} | {:error, term()}
  def definition(data) when is_map(data), do: Definition.from_map(data)
  def definition(_data), do: {:error, :not_a_definition}

  @doc "A subject, from `%{\"kind\", \"id\", \"key\"}`."
  @spec subject(map() | String.t()) :: Subject.t() | :tools | nil
  def subject("tools"), do: :tools

  def subject(%{"kind" => kind, "id" => id} = data) when kind in ["agent", "tool", "composition"],
    do: %Subject{kind: String.to_existing_atom(kind), id: id, key: data["key"]}

  def subject(_data), do: nil

  @doc """
  Attributes to write to `module`, from the wire: only the schema's own fields,
  as atoms, and nothing else.
  """
  @spec attrs(module(), map()) :: map()
  def attrs(module, data) when is_map(data) do
    fields = Map.new(module.__schema__(:fields), &{Atom.to_string(&1), &1})

    for {key, value} <- data, field = fields[to_string(key)], into: %{} do
      {field, value}
    end
  end

  def attrs(_module, _data), do: %{}

  @doc "A node claim, from the wire."
  @spec claim(map()) :: map()
  def claim(data) when is_map(data) do
    %{
      id: data["id"],
      node_id: data["node_id"],
      label: data["label"],
      predecessors: List.wrap(data["predecessors"]),
      mode: data["mode"]
    }
  end

  @doc "A captured trace event, from the wire."
  @spec event(map()) :: map()
  def event(data) when is_map(data) do
    %{
      trace_id: data["trace_id"],
      seq: data["seq"],
      type: data["type"],
      payload: data["payload"] || %{}
    }
  end

  @doc "One suite result, from the wire."
  @spec result(map()) :: map()
  def result(data) when is_map(data) do
    %{
      test_case_id: data["test_case_id"],
      outcome: data["outcome"],
      samples_run: data["samples_run"],
      samples_passed: data["samples_passed"],
      assertion_results: data["assertion_results"] || [],
      run_ids: data["run_ids"] || [],
      required: data["required"]
    }
  end

  @doc "A suite manifest, from what `encode_manifest/1` produced."
  @spec manifest(map()) :: {:ok, map()} | {:error, term()}
  def manifest(data) when is_map(data) do
    with {:ok, live} <- live(data["live"]) do
      {:ok,
       %{
         subject: subject(data["subject"]),
         cases: records(TestCase, data["cases"]),
         fixtures:
           Map.new(data["fixtures"] || %{}, fn {id, fixture} -> {id, record(Fixture, fixture)} end),
         revision_id: data["revision_id"],
         live: live,
         live_version_id: data["live_version_id"]
       }}
    end
  end

  defp live(nil), do: {:ok, nil}
  defp live(%{"type" => "definition", "value" => value}), do: definition(value)

  defp live(%{"type" => "composition_version", "value" => value}),
    do: {:ok, record(CompositionVersion, value)}

  defp live(%{"type" => "tool_contract", "value" => value}),
    do: {:ok, record(ToolContract, value)}

  defp live(_other), do: {:ok, nil}
end
