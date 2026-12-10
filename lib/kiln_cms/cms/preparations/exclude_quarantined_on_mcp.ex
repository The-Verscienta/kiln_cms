defmodule KilnCMS.CMS.Preparations.ExcludeQuarantinedOnMcp do
  @moduledoc """
  Leaves quarantined media (#1122) out of a read that came through `/mcp`
  (`kiln_surface: :mcp`, set by `KilnCMSWeb.Plugs.McpSurface`) — the
  `read_media` and `search_media` tools (#3340).

  The read policy admits a quarantined row to editors on purpose: the library
  shows them an upload that is still being processed. A quarantined item's
  `url` points at nothing a reader can fetch yet, and its metadata has not been
  stripped, so a model that picks one for `featured_image_id` or an image
  block links a broken (or not yet scrubbed) file. Over MCP no role gets them;
  every other surface is unchanged.

  Only the top-level query sees the mark: Ash passes just the `shared`
  context to a relationship load, so this does not reach media loaded *through*
  another resource (no `/mcp` tool loads media that way today).
  """
  use Ash.Resource.Preparation

  require Ash.Query

  @impl true
  def prepare(%{context: %{kiln_surface: :mcp}} = query, _opts, _context),
    do: Ash.Query.filter(query, quarantined == false)

  def prepare(query, _opts, _context), do: query
end
