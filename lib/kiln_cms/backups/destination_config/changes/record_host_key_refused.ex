defmodule KilnCMS.Backups.DestinationConfig.Changes.RecordHostKeyRefused do
  @moduledoc """
  `:record_host_key_refused` (#3427): stamps `host_key_refused_at` when an
  SFTP contact met another key than the trusted one, with the time it was
  refused (`refused_at`, #3767: now, unless the stamp is written late).

  The write matches the row only while both hold:

    * its stored fingerprint is still the `fingerprint` argument, the key the
      refused contact expected: a contact that began before a platform admin
      trusted a new key must not reset the new key's proof;
    * no refusal as late as this one is stored: a late stamp never moves the
      stored time back.

  A row that no longer matches is `Ash.Error.Changes.StaleRecord`: there is
  nothing left to stamp, and the caller ignores it.
  """
  use Ash.Resource.Change

  require Ash.Expr

  @impl true
  def change(changeset, _opts, _context) do
    fingerprint = Ash.Changeset.get_argument(changeset, :fingerprint)
    refused_at = Ash.Changeset.get_argument(changeset, :refused_at) || DateTime.utc_now()

    changeset
    |> Ash.Changeset.force_change_attribute(:host_key_refused_at, refused_at)
    |> Ash.Changeset.filter(
      Ash.Expr.expr(
        fragment("(? ->> 'fingerprint') = ?::text", host_key, ^fingerprint) and
          (is_nil(host_key_refused_at) or host_key_refused_at < ^refused_at)
      )
    )
  end
end
