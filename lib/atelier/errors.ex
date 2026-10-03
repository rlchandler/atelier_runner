defmodule Atelier.Errors do
  @moduledoc """
  A changeset's own words, as one sentence a person can read.

  Four places used to do this and they did not agree: two walked only the
  top-level errors and so lost anything an embed reported, and none of them
  interpolated Ecto's message options, which is why a length error could reach
  a screen reading "should be at most %{count} character(s)".

  There is one implementation here because the alternative — a private copy
  next to each caller — is how those four came to disagree.

  Internal. The public API is `Atelier`.
  """

  @doc """
  Every error in `changeset`, including those its embedded changesets report,
  as `"field: message; other: message"`.

  Ecto stores a message and the options it was built with, so
  `{"should be at most %{count} character(s)", count: 40}` becomes "should be
  at most 40 character(s)" rather than the template.
  """
  @spec sentence(Ecto.Changeset.t()) :: String.t()
  def sentence(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(&interpolate/1)
    |> Enum.map_join("; ", fn {field, messages} ->
      "#{field}: #{messages |> List.flatten() |> Enum.join(", ")}"
    end)
  end

  defp interpolate({message, opts}) do
    Enum.reduce(opts, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string_safely(value))
    end)
  end

  defp interpolate(message) when is_binary(message), do: message

  defp to_string_safely(value) when is_binary(value), do: value
  defp to_string_safely(value) when is_atom(value), do: Atom.to_string(value)
  defp to_string_safely(value) when is_number(value), do: to_string(value)
  defp to_string_safely(value), do: inspect(value)
end
