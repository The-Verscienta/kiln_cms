defmodule KilnCMSWeb.AshConflictErrors do
  @moduledoc """
  Client-facing translations of `KilnCMS.CMS.Errors.WriteConflict`: a write that
  lost a race to another write on a record that is still there (#4030, #4070).

  JSON:API answers **409 Conflict** with code `conflict`, and `etag`,
  `lock_version`, `state` and `current_state` in `meta`. `current_state` repeats
  `state` under the name the `409` `invalid_state_transition` uses
  (`KilnCMSWeb.AshStateMachineErrors`), which is where the official clients look
  for it. GraphQL has no status, so the same code and values ride in the error's
  `vars`. An MCP tool error is text only, so it is the message: what happened,
  that nothing was written, and to read the record again and retry.

  A transport concern, like `KilnCMSWeb.AshPreconditionErrors` beside it.
  """

  alias KilnCMS.CMS.Errors.WriteConflict

  @doc false
  def vars(%WriteConflict{lock_version: version, state: state}) do
    %{
      lock_version: version,
      state: to_string(state),
      current_state: to_string(state),
      etag: KilnCMSWeb.ContentETag.etag(%{lock_version: version, state: state})
    }
  end

  defimpl AshJsonApi.ToJsonApiError, for: KilnCMS.CMS.Errors.WriteConflict do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 409,
        code: "conflict",
        title: "Conflict",
        detail: Exception.message(error),
        meta: KilnCMSWeb.AshConflictErrors.vars(error)
      }
    end
  end

  defimpl AshGraphql.Error, for: KilnCMS.CMS.Errors.WriteConflict do
    def to_error(error) do
      %{
        message: Exception.message(error),
        short_message: "conflict",
        code: "conflict",
        vars: KilnCMSWeb.AshConflictErrors.vars(error),
        fields: []
      }
    end
  end

  defimpl AshAi.ToToolError, for: KilnCMS.CMS.Errors.WriteConflict do
    def to_tool_error(error), do: Exception.message(error)
  end
end
