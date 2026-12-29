defmodule KilnCMS.CMS.Changes.MaskHiddenFields do
  @moduledoc """
  Leaves out of the record a write returns what the writer's own read of it
  would leave out: the private custom fields an editor's read restriction hides
  (`field_read_grants`, #2281), and for a writer below editor every custom field
  the type does not publicly declare and every reference to a document they
  cannot read.

  `Preparations.MaskPrivateFields` and `Preparations.MaskUnreadableReferences`
  mask what a READ returns, but a create or update hands back the record it just
  wrote — and that is what JSON:API, GraphQL, MCP and the console serialize in
  reply. The write itself is untouched (`Changes.RestoreHiddenFields` keeps the
  hidden values in the row): this runs as an `after_transaction` hook, registered
  last among the resource's changes, so no other hook, version or notification
  builds on the masked record.

  Below editor there is one such writer, a `:draft_write` API key
  (`KilnCMS.Accounts.Checks.DraftWriteKey`): a field's default, or what an
  editor filled in on the draft since, is on the row and not in the reply.

  What is served, rather than edited, has its formatted text sanitized as a read
  of it would (`Preparations.CleanFormattedText`).

  A membership that can't be read by then raises (`Scoping.LookupError`), though
  the row is stored: the writer is told to try again and is shown nothing. Do not
  mask by grants read before the write instead. They may have been taken away
  since. Nor hide every private field: the console goes on from the record a save
  returns, and its next save would clear what is missing from it.

  Skipped like the read mask: `authorize?: false` writes (internal plumbing
  whose result may be written back), a `KilnCMS.SystemActor` and admins.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.HiddenFields
  alias KilnCMS.CMS.Preparations.CleanFormattedText
  alias KilnCMS.CMS.Preparations.MaskPrivateFields
  alias KilnCMS.CMS.Preparations.MaskUnreadableReferences

  @impl true
  # authorize?: false — a match on the write's own flag, not a bypass.
  def change(changeset, _opts, %{authorize?: false}), do: changeset
  def change(changeset, _opts, %{actor: %KilnCMS.SystemActor{}}), do: changeset

  def change(changeset, _opts, %{actor: %{} = actor} = context) do
    changeset = mask_hidden(changeset, actor)

    # After the masks: hooks run in the order they are added.
    if CleanFormattedText.served?(changeset, context),
      do: mask(changeset, &hd(CleanFormattedText.clean([&1], &2))),
      else: changeset
  end

  def change(changeset, _opts, _context), do: changeset

  defp mask_hidden(changeset, actor) do
    case Scoping.effective_tier(actor, changeset) do
      :admin ->
        changeset

      :editor ->
        mask(changeset, fn record, tenant ->
          HiddenFields.drop(record, HiddenFields.names(actor, record, tenant))
        end)

      _below_editor ->
        mask(changeset, fn record, tenant ->
          [record]
          |> MaskPrivateFields.keep_public(tenant)
          |> MaskUnreadableReferences.mask(actor, tenant)
          |> hd()
        end)
    end
  end

  defp mask(changeset, mask) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} -> {:ok, mask.(record, changeset.tenant)}
      _changeset, other -> other
    end)
  end
end
