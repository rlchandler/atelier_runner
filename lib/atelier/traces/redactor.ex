defmodule Atelier.Traces.Redactor do
  @moduledoc """
  Scrubs secrets out of captured payloads before they are persisted.

  In development these payloads are test prompts; in staging and production
  they are **customer data** — user messages, project contents, and whatever
  credentials got passed to a tool. Redaction defaults on.

  ## Mark, don't truncate

  Redacted values become `"__redacted__"` rather than being dropped or
  shortened. A shortened request is not replayable, and replay fidelity is
  the whole point of capturing `llm_interaction` — so the shape survives,
  only the value goes.

  ## What this cannot do

  It matches secrets by **key name**, so it cannot scrub PII from free-text
  user messages. Captured production conversations therefore inherit whatever
  retention and privacy obligations customer data carries.

  Key names are matched exactly against a list and by suffix (`_api_key`,
  `_secret`, `_token`, `_password`, `_credentials`), hyphens normalised to
  underscores so a header spelling matches a body one. It does not match on
  `_key` or `_id`, which would redact `idempotency_key` and `client_id` and
  break the replay the capture exists for.

  Internal. The public API is `Atelier`.
  """

  @placeholder "__redacted__"

  @secret_keys ~w(
    api_key apikey authorization proxy_authorization auth_token access_token
    refresh_token bearer password passwd secret token private_key session_token
    aws_secret_access_key aws_access_key_id credentials cookie set_cookie
  )

  # Exact names are not enough, and the four that got through say why: a request
  # header is `x-api-key`, an OAuth body carries `client_secret`, a session
  # carries `cookie`, and a provider config carries `openai_api_key`. Every one
  # of those is the same kind of secret under a name the list happened not to
  # hold, so the list is the wrong shape — a suffix is what these share.
  #
  # Deliberately not `_key`: `idempotency_key`, `partition_key` and `cache_key`
  # are not secrets, and redacting them would break replay, which is the thing
  # capture exists for. Nor `_id`: `client_id` travels beside `client_secret`
  # precisely because it is not one.
  @secret_suffixes ~w(_api_key _apikey _secret _token _password _credentials)

  @doc "Recursively redact secret-keyed values in `term`. A no-op when the switch is off."
  @spec redact(term()) :: term()
  def redact(term) do
    if Atelier.Observability.redact?(), do: scrub(term), else: term
  end

  @doc "Redact unconditionally, ignoring the switch."
  @spec force(term()) :: term()
  def force(term), do: scrub(term)

  @doc "The marker left in place of a redacted value."
  def placeholder, do: @placeholder

  defp scrub(%DateTime{} = value), do: value
  defp scrub(%NaiveDateTime{} = value), do: value

  defp scrub(%{} = map) when not is_struct(map) do
    Map.new(map, fn {key, value} ->
      if secret_key?(key), do: {key, @placeholder}, else: {key, scrub(value)}
    end)
  end

  # Structs reaching here are already-serialized shapes; treat as opaque.
  defp scrub(%_{} = struct), do: struct
  defp scrub(list) when is_list(list), do: Enum.map(list, &scrub/1)
  defp scrub(other), do: other

  defp secret_key?(key) when is_atom(key), do: secret_key?(Atom.to_string(key))

  defp secret_key?(key) when is_binary(key) do
    # Header names arrive hyphenated (`x-api-key`) and body keys underscored;
    # one spelling to compare against either.
    normalized = key |> String.downcase() |> String.replace("-", "_")

    normalized in @secret_keys or String.ends_with?(normalized, @secret_suffixes)
  end

  defp secret_key?(_), do: false
end
