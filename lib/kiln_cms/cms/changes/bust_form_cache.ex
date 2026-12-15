defmodule KilnCMS.CMS.Changes.BustFormCache do
  @moduledoc """
  Clears the delivery caches on every node after any form (or form-field)
  write. A form may be embedded on any number of published pages via the
  `:form` block — the blast radius isn't a single `{type, slug}` — so this is
  the wide-radius invalidation, as for media edits. Forms change rarely; a
  full clear is cheap.

  Cluster-wide, because what a form renders now includes whether it draws a
  human-verification widget (#2249): a node still holding the old payload
  would serve a page without the widget whose submissions are then held, or
  one with a widget its policy no longer allows.

  Scoped to the form's site and to the delivery *payloads*
  (`KilnCMS.Cache.bust_form_payloads/1`) — the only shape that embeds a form.
  A full clear (`ClusterBust.broadcast_clear/0`) would also drop every site's
  published records and the fired-artifact cache, which only carries a
  `data-kiln-form` placeholder.

  After the transaction rather than after the action: a page rebuilt between
  the bust and the commit would read the old form and be cached again. For the
  same reason the bust goes through `KilnCMS.AfterCommit.run/1`: a write run
  inside a transaction it did not open (a form duplicate, a field reorder —
  `KilnCMS.Forms.Duplicate`, `KilnCMS.Forms.FieldOrder`) has no own
  transaction to wait for, so the bust is held until the outer one commits,
  and dropped if it rolls back.

  ## One bust per batch

  A batch of writes to one form (a field reorder, a form duplicate) busts once,
  not once per row (#2503): each bust is a prefix walk of the site's payloads
  on every node. Such a caller marks its writes with `form_cache_bust:
  :caller` in the action context (a reorder's `form_field_reorder: true`
  counts too), this change then skips them, and the caller queues its single
  `KilnCMS.Cache.bust_form_payloads/1` through `KilnCMS.AfterCommit.run/1`
  inside the same `deferring/1` block (`KilnCMS.Forms.FieldOrder`,
  `KilnCMS.Forms.Duplicate`).
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    if caller_busts?(changeset.context),
      do: changeset,
      else: bust_after_transaction(changeset)
  end

  # The caller busts once for its whole batch (see "One bust per batch").
  defp caller_busts?(context),
    do: context[:form_cache_bust] == :caller or context[:form_field_reorder] == true

  defp bust_after_transaction(changeset) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:error, _error} = result ->
        result

      changeset, result ->
        org_id = org_id(changeset, result)
        KilnCMS.AfterCommit.run(fn -> KilnCMS.Cache.bust_form_payloads(org_id) end)
        result
    end)
  end

  defp org_id(_changeset, {:ok, %{org_id: org_id}}) when is_binary(org_id), do: org_id
  defp org_id(%{data: %{org_id: org_id}}, _result) when is_binary(org_id), do: org_id
  defp org_id(_changeset, _result), do: nil
end
