defmodule KilnCMS.Security.UpdaterCredential.Changes.GenerateToken do
  @moduledoc """
  Makes the token of a `KilnCMS.Security.UpdaterCredential` at `:mint`:
  `kilnup_<8 hex>_<52 base32>`.

  The eight hex characters are four random bytes, kept with the `kilnup_` in
  front as `token_prefix`. The 52 characters are 32 random bytes, the secret.
  The two are drawn apart, so what a list shows says nothing about the
  secret. Only the SHA-256 of the whole token is stored
  (`KilnCMS.Security.UpdaterCredential.hash_token/1`); the token itself is
  put in the result's metadata as `plaintext_token`, once.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.UpdaterCredential

  @impl true
  def change(changeset, _opts, _context) do
    shown =
      UpdaterCredential.prefix() <>
        "_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    secret = Base.encode32(:crypto.strong_rand_bytes(32), case: :lower, padding: false)
    token = shown <> "_" <> secret

    changeset
    |> Ash.Changeset.force_change_attribute(:token_prefix, shown)
    |> Ash.Changeset.force_change_attribute(:token_hash, UpdaterCredential.hash_token(token))
    |> Ash.Changeset.after_action(fn _changeset, credential ->
      {:ok, Ash.Resource.put_metadata(credential, :plaintext_token, token)}
    end)
  end
end
