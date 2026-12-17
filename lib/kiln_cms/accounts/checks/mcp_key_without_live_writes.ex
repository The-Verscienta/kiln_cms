defmodule KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites do
  @moduledoc """
  Matches an `/mcp` tool call made with an API key that was not minted with
  `live_writes: true` (`KilnCMS.Accounts.ApiKey`, "Live writes").

  Some MCP writes have no draft: renaming a tag or a category changes what
  readers see the moment the call returns. Those, and every payload-link
  write over MCP, take a capability the key's minting admin chose on
  purpose, not just a write key on an editor account.

  `KilnCMS.CMS.Taxonomy` (`:update`) and `KilnCMS.CMS.ContentLink`
  (`:create_link`, `:update_link`) `forbid_if` this check **above** the
  `OrgAdmin` rule that admits admins to everything, so a key on an admin
  account is held to it too.

  What counts as an MCP call:

    * `changeset.context.kiln_surface == :mcp`, set by
      `KilnCMSWeb.Plugs.McpSurface` on every `/mcp` request;
    * or AshAi's tool-listing probe (`context.private.ash_ai_pre_check?`),
      which asks `Ash.can?/3` whether to offer a tool at all. Matching it
      keeps the gated tools out of `tools/list` for such a key, and AshAi
      answers a direct `tools/call` for an unlisted tool with "Tool not found"
      without reaching the action. Only AshAi sets that private key, and a
      client cannot write `private`.

  JSON:API, GraphQL, the console and session actors never match: there the
  role policies decide, as before. A key record that cannot be inspected
  fails closed (matches).
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(_opts), do: "an MCP call with an API key that cannot make live writes"

  @impl Ash.Policy.SimpleCheck
  def match?(%{__metadata__: %{using_api_key?: true} = metadata}, context, _opts) do
    mcp?(context) and not live_writes?(metadata[:api_key])
  end

  def match?(_actor, _context, _opts), do: false

  @doc "Whether `key` carries the live-writes capability."
  @spec live_writes?(term()) :: boolean()
  def live_writes?(%KilnCMS.Accounts.ApiKey{access: :read_write, live_writes: true}), do: true
  def live_writes?(_key), do: false

  defp mcp?(%{subject: %{context: %{kiln_surface: :mcp}}}), do: true
  defp mcp?(%{subject: %{context: %{private: %{ash_ai_pre_check?: true}}}}), do: true
  defp mcp?(_context), do: false
end
