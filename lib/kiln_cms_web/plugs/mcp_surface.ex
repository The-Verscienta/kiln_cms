defmodule KilnCMSWeb.Plugs.McpSurface do
  @moduledoc """
  Marks a `/mcp` request in the Ash context (`kiln_surface: :mcp`), so an
  action can tell a tool call from the same action reached through JSON:API,
  GraphQL or the editor.

  `AshAi.Mcp.Router` runs each tool with `Ash.PlugHelpers.get_context/1`, so
  the mark reaches the changeset as `changeset.context.kiln_surface`. It is
  read by `KilnCMS.CMS.Validations.McpDraftOnly`, which keeps `create_*` and
  `update_*` off publish dates and `update_*` off live, scheduled and
  release-held records (docs/mcp.md, "Live records"); by
  `KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites`, which keeps the tools
  that change the public site at once (`update_tag`, `update_category`,
  `create_content_link`, `update_content_link`) to keys minted with the
  live-writes capability; by `KilnCMS.CMS.Changes.RecordApiKeyLiveWrite`,
  which names the surface in its security event; and by
  `KilnCMS.CMS.Preparations.ExcludeQuarantinedOnMcp`, which keeps quarantined
  uploads out of `read_media`/`search_media`.

  It also puts the request's security context (address, user agent:
  `KilnCMS.Security.Recorder.context/1`) in the Ash context, so a security
  event a tool call records says where the call came from.

  Only the tool's own query or changeset sees it. Ash hands a relationship
  load the `shared` context alone, so a rule keyed on this mark does not
  apply to records loaded *through* another resource: a tool that loads
  media (or anything else guarded this way) as a relationship needs its own
  guard.

  The `kiln_surface` key is top-level context, not `shared`: a change that builds its own
  changeset (the working copy's `:update` probe in
  `KilnCMS.CMS.Changes.StageWorkingFields`) does not carry it, which is what
  lets `save_*_working_copy` validate its held fields through `:update`.
  """
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    context =
      (Ash.PlugHelpers.get_context(conn) || %{})
      |> Map.merge(KilnCMS.Security.Recorder.context(conn))
      |> Map.put(:kiln_surface, :mcp)
      |> KilnCMS.CMS.Preparations.CleanFormattedText.mark()

    Ash.PlugHelpers.set_context(conn, context)
  end
end
