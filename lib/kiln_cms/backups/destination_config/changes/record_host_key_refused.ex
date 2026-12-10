defmodule KilnCMS.Backups.DestinationConfig.Changes.RecordHostKeyRefused do
  @moduledoc """
  `:record_host_key_refused` (#3427): stamps `host_key_refused_at` when an
  SFTP contact met another key than the trusted one.

  The write matches the row only while its stored fingerprint is still the
  `fingerprint` argument, the key the refused contact expected: a contact
  that began before a platform admin trusted a new key must not reset the
  new key's proof. A row that no longer matches is
  `Ash.Error.Changes.StaleRecord`, which the caller ignores.
  """
  use Ash.Resource.Change

  require Ash.Expr

  @impl true
  def change(changeset, _opts, _context) do
    fingerprint = Ash.Changeset.get_argument(changeset, :fingerprint)

    changeset
    |> Ash.Changeset.force_change_attribute(:host_key_refused_at, DateTime.utc_now())
    |> Ash.Changeset.filter(
      Ash.Expr.expr(fragment("(? ->> 'fingerprint') = ?::text", host_key, ^fingerprint))
    )
  end
end
