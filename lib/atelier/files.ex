defmodule Atelier.Files do
  @moduledoc """
  Files an agent wrote, read back for checking.

  A tool that writes to disk leaves two records: what the model asked it to
  write, captured in the trace or the run, and the file itself. The screens
  show the file as it is now, and what this call wrote when the two differ,
  so someone can decide whether the agent got it right without opening a
  terminal.

  The library does not know which tools write files, or where a host allows
  reading. The host says, through this behaviour:

      config :atelier, files: MyApp.AgentAdapters.Files

      defmodule MyApp.AgentAdapters.Files do
        @behaviour Atelier.Files

        def written("write_terraform_file", args, result),
          do: [%{path: written_path(result) || args["file_path"], content: args["terraform_code"]}]

        def written(_tool, _args, _result), do: []

        def read(path) do
          if String.starts_with?(path, "/tmp/infra-build/"),
            do: File.read(path),
            else: {:error, :denied}
        end
      end

  Optional. With no module configured, no tool call offers a file to view.

  `read/1` is the host's fence. The builder shows whatever it returns to
  anyone who can open a trace, so it should refuse anything outside the
  directories agents write to, rather than trusting the path a model chose.
  """

  alias Atelier.Config

  @typedoc "One file a tool call wrote: where, and what it was asked to write."
  @type written :: %{path: String.t(), content: String.t() | nil}

  @typedoc """
  A file as the modal shows it.

  `state` says what `content` is: `:on_disk` is the file now; `:uploaded` is
  what a runner elsewhere uploaded from its own disk (`Atelier.Store.put_file/3`);
  `:missing`, `:denied` and `:unreadable` mean neither had an answer and
  `content` falls back to what the call wrote. `differs?` is set when both are known and
  disagree, which is how a later overwrite shows up.
  """
  @type view :: %{
          path: String.t(),
          name: String.t(),
          state: :on_disk | :uploaded | :missing | :denied | :unreadable,
          content: String.t() | nil,
          binary?: boolean(),
          truncated?: boolean(),
          size: non_neg_integer() | nil,
          lines: non_neg_integer() | nil,
          captured: String.t() | nil,
          differs?: boolean(),
          reason: String.t() | nil
        }

  @doc """
  The files this tool call wrote, if any.

  `arguments` is what the model sent and `result` what the tool answered,
  as captured; either may be a JSON string or already decoded. The host
  names the files.
  """
  @callback written(tool :: String.t(), arguments :: map(), result :: String.t() | map() | nil) ::
              [written()]

  @doc "The file at `path`, or why not."
  @callback read(path :: String.t()) :: {:ok, binary()} | {:error, :not_found | :denied | term()}

  @max_bytes 200_000

  @doc "Whether a host has said which tools write files."
  @spec enabled?() :: boolean()
  def enabled?, do: not is_nil(Config.files())

  @doc """
  The files a tool call wrote, by asking the host.

  Empty when no host module is configured, when the tool is not one that
  writes, or when the host's answer is malformed — a screen never fails over
  a button it could simply not show.
  """
  @spec written(String.t() | nil, term(), term()) :: [written()]
  def written(tool, arguments, result) when is_binary(tool) do
    case Config.files() do
      nil ->
        []

      module ->
        module.written(tool, decode(arguments) |> as_map(), decode(result))
        |> List.wrap()
        |> Enum.filter(&(is_map(&1) and is_binary(&1[:path]) and &1[:path] != ""))
        |> Enum.map(&%{path: &1.path, content: text_or_nil(&1[:content])})
    end
  rescue
    _ -> []
  end

  def written(_tool, _arguments, _result), do: []

  @doc "What the call wrote to `path`, from a `written/3` answer, or nil."
  @spec captured([written()], String.t()) :: String.t() | nil
  def captured(files, path) when is_list(files) and is_binary(path) do
    case Enum.find(files, &(&1.path == path)) ||
           Enum.find(files, &(Path.basename(&1.path) == Path.basename(path))) do
      nil -> nil
      file -> file.content
    end
  end

  @doc """
  The file at `path` as the modal shows it, with what the call wrote as the
  fallback when the disk cannot answer and as the comparison when it can.
  """
  @spec open(String.t(), String.t() | nil) :: view()
  def open(path, captured \\ nil) when is_binary(path) do
    base = %{
      path: path,
      name: Path.basename(path),
      captured: captured,
      differs?: false,
      binary?: false,
      truncated?: false,
      size: nil,
      lines: nil,
      reason: nil
    }

    case read(path) do
      {:ok, content} ->
        view(path, content, captured, :on_disk)

      {:error, reason} ->
        Map.merge(base, %{
          state: state_of(reason),
          content: captured,
          lines: captured && line_count(captured),
          reason: reason_text(reason)
        })
    end
  end

  @doc false
  # A file whose bytes are in hand, as the modal shows it — from the disk, or
  # from an upload a runner sent.
  @spec view(String.t(), binary(), String.t() | nil, :on_disk | :uploaded) :: view()
  def view(path, content, captured, state) when is_binary(content) do
    {shown, truncated?} = cap(content)
    binary? = not text?(shown)

    %{
      path: path,
      name: Path.basename(path),
      captured: captured,
      state: state,
      content: if(binary?, do: nil, else: shown),
      binary?: binary?,
      truncated?: truncated?,
      size: byte_size(content),
      lines: if(binary?, do: nil, else: line_count(content)),
      differs?: is_binary(captured) and not binary? and captured != content,
      reason: nil
    }
  end

  defp read(path) do
    case Config.files() do
      nil -> {:error, :denied}
      module -> module.read(path)
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp state_of(:enoent), do: :missing
  defp state_of(:not_found), do: :missing
  defp state_of(:denied), do: :denied
  defp state_of(:eacces), do: :denied
  defp state_of(_), do: :unreadable

  defp reason_text(:enoent), do: nil
  defp reason_text(:not_found), do: nil
  defp reason_text(:denied), do: nil
  defp reason_text(reason) when is_atom(reason), do: to_string(:file.format_error(reason))
  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  defp cap(content) when byte_size(content) > @max_bytes,
    do: {binary_part(content, 0, @max_bytes), true}

  defp cap(content), do: {content, false}

  defp text?(content), do: String.valid?(content) and not String.contains?(content, <<0>>)

  defp line_count(""), do: 0
  defp line_count(text), do: text |> String.split("\n") |> length()

  defp decode(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> value
    end
  end

  defp decode(value), do: value

  defp as_map(value) when is_map(value), do: value
  defp as_map(_value), do: %{}

  defp text_or_nil(value) when is_binary(value), do: value
  defp text_or_nil(_value), do: nil
end
