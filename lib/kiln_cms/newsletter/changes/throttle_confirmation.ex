defmodule KilnCMS.Newsletter.Changes.ThrottleConfirmation do
  @moduledoc """
  Charges `:subscribe`'s confirmation mail against its per-address budget
  (#2500, `KilnCMS.Newsletter.ConfirmationThrottle`).

  A refusal is not an error. It sets `confirmation_throttled?: true` in the
  changeset's context, the subscribe goes ahead, and
  `KilnCMS.Newsletter.Changes.SendConfirmationEmail` sends nothing. The caller
  sees the same success either way, so the cooldown says nothing about which
  addresses are pending.

  Charged from `before_transaction`, for the reason in
  `KilnCMS.Accounts.Changes.ThrottleRegistration`: the budget lives in
  Postgres, and a charge made inside the create's transaction would be refunded
  by its rollback. It is a hook, not the `change/3` body, because the admin
  form at `/editor/newsletter` builds this changeset on every keystroke
  (`AshPhoenix.Form.validate/2`), and only a submit may spend budget.

  ## An admin's add is not charged

  The cooldown bounds the anonymous endpoint. An administrator adding someone
  at `/editor/newsletter` runs the same action with an actor, and is neither
  charged nor refused: a visitor who lost the first mail and asks an admin to
  add them gets it, rather than a silent success with no mail behind it.
  """
  use Ash.Resource.Change

  alias KilnCMS.Newsletter.ConfirmationThrottle

  @impl true
  def change(changeset, _opts, %{actor: actor}) when not is_nil(actor), do: changeset

  def change(changeset, _opts, _context) do
    Ash.Changeset.before_transaction(changeset, fn changeset ->
      org_id = Ash.Changeset.get_attribute(changeset, :org_id)
      email = Ash.Changeset.get_attribute(changeset, :email)

      if ConfirmationThrottle.allow?(org_id, email) do
        changeset
      else
        Ash.Changeset.set_context(changeset, %{confirmation_throttled?: true})
      end
    end)
  end
end
