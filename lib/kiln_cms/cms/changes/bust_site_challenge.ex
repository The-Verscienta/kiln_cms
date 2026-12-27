defmodule KilnCMS.CMS.Changes.BustSiteChallenge do
  @moduledoc """
  Drops a site's cached human-verification settings after any write to them
  (#2505), on every node, so its forms stop using the old provider and keys at
  once. A node that kept them would draw a widget whose answers no longer verify.

  After the transaction, not in it, for the reason `BustCodeInjection` gives: a
  node that re-read before the commit would cache the old row again.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn _changeset, result ->
      with {:ok, record} <- result, do: KilnCMS.Cache.bust_site_challenge(record.org_id)
      result
    end)
  end
end
