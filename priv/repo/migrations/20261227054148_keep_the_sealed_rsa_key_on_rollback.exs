defmodule KilnCMS.Repo.Migrations.KeepTheSealedRsaKeyOnRollback do
  @moduledoc """
  Changes nothing on the way up. On the way down it stops the rollback of
  `ProvenanceSealedRsaKey`, the migration before it, while that would destroy a key.

  That one drops `provenance_settings.sealed_private_key`, which holds the only copy
  of the instance's RSA signing key. Written by hand and on its own, so that the
  generated migration stays as generated.
  """
  use Ecto.Migration

  def up, do: :ok

  def down do
    %{rows: [[stored]]} =
      repo().query!(
        "SELECT count(*) FROM provenance_settings WHERE sealed_private_key IS NOT NULL"
      )

    if stored > 0 do
      raise """
      Rolling back further would destroy the only copy of the RSA content-signing key \
      (provenance_settings.sealed_private_key). Nothing changed.

      To go back to an earlier release, change the image and leave this migration in \
      place: that release runs with it. See "If Kiln refuses the stored RSA key" in \
      docs/provenance.md.
      """
    end
  end
end
