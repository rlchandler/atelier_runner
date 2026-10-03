defmodule Atelier.Correlation.Links do
  @moduledoc """
  Where a correlation value leads, when the host knows.

  A trace records that it was about a conversation, a project, a background
  job — ids the library stores and cannot interpret. The host can: it has a
  page for each of those things. This is the one callback that turns an id on
  a trace into a link to it, and the screens render every correlation value
  through it, as a link when the host answers and as text when it does not.

      config :atelier, correlation_links: MyApp.AgentAdapters.CorrelationLinks

      defmodule MyApp.AgentAdapters.CorrelationLinks do
        @behaviour Atelier.Correlation.Links

        def href(:conversation_id, id), do: "/conversations/" <> id
        def href(:oban_job_id, id), do: "/observability/jobs/" <> to_string(id)
        def href(_field, _value), do: nil
      end

  Optional. With no module configured nothing is a link, which is the honest
  default: the library does not guess at a host's routes.
  """

  @doc "The URL for `value` of the declared field `field`, or nil for no link."
  @callback href(field :: atom(), value :: term()) :: String.t() | nil
end
