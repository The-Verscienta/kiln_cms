defmodule KilnCMSWeb.Mcp.LiveWrites do
  @moduledoc """
  Counts `/mcp` calls to a tool that changes the public site at once, made
  by a key that is not offered it.

  `update_tag`, `update_category`, `create_content_link` and
  `update_content_link` take a key minted with the live-writes capability
  (`KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites`). For any other key
  AshAi leaves them out of `tools/list`, and answers a `tools/call` naming
  one with "Tool not found" before any action runs, so nothing in Ash sees
  the attempt. This handler, on AshAi's `[:ash_ai, :mcp, :tool_call, :stop]`
  span, does: a call to one of those names that resolved to no tool emits

      [:kiln_cms, :mcp, :live_write_refused]

  with measurements `%{count: 1}` and metadata `tool_name`, `key_id`,
  `key_access` (`:read`, `:read_write`, `:draft_write`) and `tenant`. Never
  the arguments: they are the text a model was asked to write.

  A key asking for a live tool it was not given is the shape of a model
  steered by text it read, so an operator may want to watch the count. It
  is telemetry only, not a security-log event: the attempt changed nothing,
  and a client can repeat it as often as it likes.
  """

  @handler_id "kiln-mcp-live-write-refused"
  @event [:kiln_cms, :mcp, :live_write_refused]
  @gated_tools ~w(update_tag update_category create_content_link update_content_link)

  @doc "The tools that take the live-writes capability."
  @spec gated_tools() :: [String.t()]
  def gated_tools, do: @gated_tools

  @doc "The telemetry event emitted for a refused call."
  @spec event() :: [atom()]
  def event, do: @event

  @doc "Attach the handler. Called once from `KilnCMS.Application`."
  @spec attach() :: :ok | {:error, :already_exists}
  def attach do
    :telemetry.attach(
      @handler_id,
      [:ash_ai, :mcp, :tool_call, :stop],
      &__MODULE__.handle_event/4,
      nil
    )
  end

  @doc "Detach what `attach/0` attached."
  @spec detach() :: :ok | {:error, :not_found}
  def detach, do: :telemetry.detach(@handler_id)

  @doc false
  @spec handle_event([atom()], map(), map(), term()) :: :ok
  def handle_event(_event, _measurements, %{tool: nil, tool_name: name} = metadata, _config)
      when name in @gated_tools do
    key = api_key(metadata[:actor])

    :telemetry.execute(@event, %{count: 1}, %{
      tool_name: name,
      key_id: key && key.id,
      key_access: key && key.access,
      tenant: metadata[:tenant]
    })
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  defp api_key(%{__metadata__: %{using_api_key?: true, api_key: %{id: _} = key}}), do: key
  defp api_key(_actor), do: nil
end
