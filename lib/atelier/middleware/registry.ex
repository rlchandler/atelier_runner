defmodule Atelier.Middleware.Registry do
  @moduledoc """
  How this library asks its host which middleware exists as code.

  The same split as `Atelier.Tools.Registry`, for the same reason: the
  contract — name, description, the options it takes — is data the builder owns
  and versions; the module is Elixir the host owns and reviews.

  Middleware is if anything the more dangerous half to author through a form. A
  tool the model may call is at least a thing the model chose; a middleware runs
  on every turn, sees the whole state, and can rewrite it.

      config :atelier, middleware_registry: MyApp.AtelierMiddleware
  """

  @doc "Whether a middleware name resolves to a module on this node."
  @callback implemented?(name :: String.t()) :: boolean()

  @doc "The implementing module for a name, or nil."
  @callback implementation(name :: String.t()) :: module() | nil

  @doc "Every middleware name implemented here."
  @callback implementations() :: [String.t()]
end
