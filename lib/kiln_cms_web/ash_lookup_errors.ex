defmodule KilnCMSWeb.AshLookupErrors do
  @moduledoc """
  Client-facing translations of `KilnCMS.Accounts.Scoping.LookupError`: a
  request that could not be judged, because the account's memberships could not
  be read.

  JSON:API answers **503** with code `temporarily_unavailable`; GraphQL has no
  status, so the same code rides in the error. Neither names the account or the
  site, which the error's own message does. The request may be sent again.

  Ash raises, rather than returns, an error that a policy check raised. For
  JSON that is rendered by `KilnCMSWeb.ErrorJSON` (`lookup_error?/1`,
  `api_body/0`). AshGraphql replaces a raised error with a generic one, so
  `KilnCMSWeb.Graphql.MembershipCheck` asks before the operation runs, and
  `KilnCMSWeb.Plugs.McpMembershipCheck` does before an MCP request.

  A transport concern, like `KilnCMSWeb.AshPreconditionErrors` beside it.
  """

  @doc false
  def message, do: "This request could not be authorized right now. Try again shortly."

  @doc "Whether `error` is a `LookupError`, or an Ash error that holds one."
  @spec lookup_error?(term()) :: boolean()
  defdelegate lookup_error?(error), to: KilnCMS.Accounts.Scoping

  @doc "The JSON body for one that was raised, as JSON:API gives one returned."
  @spec api_body() :: map()
  def api_body, do: KilnCMSWeb.ApiError.body(503, "temporarily_unavailable", message())

  defimpl AshJsonApi.ToJsonApiError, for: KilnCMS.Accounts.Scoping.LookupError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 503,
        code: "temporarily_unavailable",
        title: "TemporarilyUnavailable",
        detail: KilnCMSWeb.AshLookupErrors.message(),
        internal_description: Exception.message(error),
        log_level: :warning
      }
    end
  end

  defimpl AshGraphql.Error, for: KilnCMS.Accounts.Scoping.LookupError do
    def to_error(_error) do
      %{
        message: KilnCMSWeb.AshLookupErrors.message(),
        short_message: "temporarily unavailable",
        code: "temporarily_unavailable",
        vars: %{},
        fields: []
      }
    end
  end

  defimpl AshAi.ToToolError, for: KilnCMS.Accounts.Scoping.LookupError do
    def to_tool_error(_error), do: KilnCMSWeb.AshLookupErrors.message()
  end
end
