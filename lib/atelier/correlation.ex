defmodule Atelier.Correlation do
  @moduledoc """
  The host's declared correlation fields, and the single source every other layer
  reads them from.

  ## Why a declaration rather than a map

  The obvious way to make correlation portable is an opaque `metadata` map. It is
  the wrong trade: a map gives up typed columns, real indexes, and any check that
  the key you filtered on is the key you wrote. It turns a schema into a
  convention, and conventions are not enforceable.

  So the host declares its fields, and this module turns that declaration into
  the four things that would otherwise be hand-written and drift apart:

    * the migration's columns and indexes
    * the trace schema's fields
    * the trace index's filters and column labels
    * validation of the correlation options an agent is constructed with

  ## Declaring

      config :atelier,
        correlation: [
          account_id:  [type: :binary_id, label: "Account", filter: true, index: true],
          project_id:  [type: :binary_id, label: "Project"],
          oban_job_id: [
            type: :integer,
            column_type: :bigint,
            label: "Job",
            filter: true,
            index: [where: "oban_job_id IS NOT NULL"]
          ]
        ]

  `:type` is the Ecto field type; `:column_type` overrides the database column
  when the two differ, which they do for anything wider than an `:integer`.
  `:index` accepts `true` or options forwarded to `Ecto.Migration.index/3`, so a
  partial index stays expressible.

  ## Two rules that are not negotiable

  **No foreign keys.** A correlation field records what a trace was *about*, and
  a trace has to outlive that thing — it is evidence, and evidence that gets
  deleted along with its subject is worthless. The declaration has no syntax for
  a reference, deliberately.

  **Correlation is trace-level.** None of this reaches an agent definition, so it
  never touches the wire format definitions are transferred and exported in.

  ## Cost

  Fields are read through `Application.compile_env/3` where the trace schema
  needs them at compile time, so changing the declaration means recompiling the
  dependency alongside the migration. That is the price of ordinary Ecto fields
  instead of map lookups, and it is worth paying.

  Internal. The public API is `Atelier`.
  """

  alias Atelier.Correlation.Field

  @doc """
  The declared fields, normalised and validated.

  Raises on a malformed declaration rather than silently dropping a field — a
  correlation column that quietly does not exist is a filter that never matches
  and a bug nobody can see.
  """
  @spec fields() :: [Field.t()]
  def fields do
    :correlation
    |> Atelier.Config.env([])
    |> normalise!()
  end

  @doc "Just the field names, in declaration order."
  @spec names() :: [atom()]
  def names, do: Enum.map(fields(), & &1.name)

  @doc "Fields the trace index offers as filters."
  @spec filterable() :: [Field.t()]
  def filterable, do: Enum.filter(fields(), & &1.filter?)

  @doc "Fields that get a database index, with their index options."
  @spec indexed() :: [Field.t()]
  def indexed, do: Enum.reject(fields(), &(&1.index == false))

  @doc "Whether `name` is a declared correlation field."
  @spec known?(atom()) :: boolean()
  def known?(name) when is_atom(name), do: name in names()

  @doc """
  Where `value` of `field` leads, or nil.

  Answered by the host's `Atelier.Correlation.Links`, when one is configured;
  the library never guesses at a route. Only declared fields are asked about.
  """
  @spec href(atom(), term()) :: String.t() | nil
  def href(_field, nil), do: nil

  def href(field, value) when is_atom(field) do
    with true <- known?(field),
         module when is_atom(module) and not is_nil(module) <- Atelier.Config.correlation_links() do
      module.href(field, value)
    else
      _ -> nil
    end
  end

  @doc "One field by name, or nil."
  @spec fetch(atom()) :: Field.t() | nil
  def fetch(name) when is_atom(name), do: Enum.find(fields(), &(&1.name == name))

  @doc """
  Check correlation options against the declaration.

  Returns `{:ok, opts}` or `{:error, {:unknown_correlation_fields, names}}`. This
  is what turns a typo into an error where it happened, instead of a filter that
  silently never matches months later.
  """
  @spec validate_opts(keyword()) ::
          {:ok, keyword()} | {:error, {:unknown_correlation_fields, [atom()]}}
  def validate_opts(opts) when is_list(opts) do
    declared = names()

    case Enum.reject(Keyword.keys(opts), &(&1 in declared)) do
      [] -> {:ok, opts}
      unknown -> {:error, {:unknown_correlation_fields, unknown}}
    end
  end

  @doc """
  Normalise and validate a raw declaration.

  Exposed so a migration or a test can validate a declaration it was handed
  rather than the configured one.
  """
  @spec normalise!(keyword()) :: [Field.t()]
  def normalise!(declaration) when is_list(declaration) do
    unless Keyword.keyword?(declaration) do
      raise ArgumentError,
            "correlation declaration must be a keyword list, got: #{inspect(declaration)}"
    end

    Enum.map(declaration, &normalise_field!/1)
  end

  defp normalise_field!({name, opts}) when is_atom(name) and is_list(opts) do
    type =
      Keyword.get(opts, :type) ||
        raise ArgumentError, "correlation field #{inspect(name)} is missing :type"

    if Keyword.has_key?(opts, :references) do
      raise ArgumentError,
            "correlation field #{inspect(name)} declares :references — correlation fields never " <>
              "take foreign keys, because a trace has to outlive what it describes"
    end

    %Field{
      name: name,
      field_type: type,
      column_type: Keyword.get(opts, :column_type, type),
      label: Keyword.get(opts, :label, default_label(name)),
      filter?: Keyword.get(opts, :filter, false) == true,
      index: Keyword.get(opts, :index, false)
    }
  end

  defp normalise_field!(other) do
    raise ArgumentError, "malformed correlation field: #{inspect(other)}"
  end

  # "account_id" -> "Account"; the host can always override with :label.
  defp default_label(name) do
    name
    |> Atom.to_string()
    |> String.replace_suffix("_id", "")
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end
end
