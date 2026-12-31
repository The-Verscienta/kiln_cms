defmodule KilnCMSWeb.ContentSigningPhrases do
  @moduledoc """
  The translated sentences about the ML-DSA-65 provenance key (#3829), for
  `KilnCMSWeb.OverviewLive`'s strip and `KilnCMSWeb.ContentSigningLive`.

  `KilnCMS.Provenance.MlDsaKey.describe/1` and
  `KilnCMS.Provenance.Errors.SigningKeyRefused` say the same in English for the
  log and the shell. Every function here is total: a reason added there and not
  here gets a vaguer sentence rather than a crash.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.MlDsaKey

  @doc """
  What to do about a `t:KilnCMS.Provenance.MlDsaKey.problem/0`. `rotatable?` is
  whether `KilnCMS.Provenance.MlDsaKey.state/0` has no `:rotation_refusal`: only
  then is rotating offered, which a mounted key never is. The file at fault is
  in the boot log.
  """
  @spec ml_dsa_advice(MlDsaKey.problem(), boolean()) :: String.t()
  def ml_dsa_advice(:missing, _rotatable?),
    do:
      gettext(
        "Kiln makes the key about ten minutes after it starts. If that has passed, restart it, or mount a key and set KILN_PROVENANCE_ML_DSA_KEY_FILE to its path."
      )

  def ml_dsa_advice(:unsupported, _rotatable?), do: unsupported()
  def ml_dsa_advice(:unavailable, _rotatable?), do: unavailable()

  def ml_dsa_advice(:undecryptable, true),
    do:
      gettext(
        "The stored key can't be decrypted. If SECRET_KEY_BASE was changed, set PREVIOUS_SECRET_KEY_BASE to the old secret and run mix kiln.vault.reencrypt. If it is lost, rotate the key."
      )

  def ml_dsa_advice(:undecryptable, false),
    do:
      gettext(
        "The stored key can't be decrypted. If SECRET_KEY_BASE was changed, set PREVIOUS_SECRET_KEY_BASE to the old secret and run mix kiln.vault.reencrypt. If it is lost, mount a new key and set KILN_PROVENANCE_ML_DSA_KEY_FILE to its path."
      )

  def ml_dsa_advice(:rejected, true),
    do:
      gettext(
        "The stored key's private half is missing, or its parts don't belong together, so its row was changed outside Kiln. Find out what changed it, then rotate the key."
      )

  def ml_dsa_advice({:revoked, _key_id}, true),
    do: gettext("The key is revoked. Rotate it to put a new one in its place.")

  def ml_dsa_advice(_revoked_rejected_or_unreadable, _rotatable?),
    do:
      gettext(
        "The key is revoked or can't be used, and the server log says which. Mount a new one and set KILN_PROVENANCE_ML_DSA_KEY_FILE to its path."
      )

  @doc "What to do about a stored RSA key Kiln refuses (`KilnCMS.Provenance.StoredRsaKey`)."
  @spec rsa_unverified() :: String.t()
  def rsa_unverified,
    do:
      gettext(
        "Kiln can't confirm that it made this key. A key from version 1.18.1 or earlier has to be accepted once. Otherwise its row was changed outside Kiln. On the server, compare the key's id with a copy kept outside the database (KilnCMS.Release.trust_provenance_rsa_key). Without such a copy, mount a new key with KILN_PROVENANCE_KEY_FILE, then re-fire existing content to sign it with the new key."
      )

  @doc "What to do when the mail key is to sign content and Kiln can't confirm it."
  @spec mail_key_unconfirmed() :: String.t()
  def mail_key_unconfirmed,
    do:
      gettext(
        "Content is set to be signed with the mail key, and Kiln refuses that key, so what it signed can't be verified either. The Mail page says what to do. Then re-fire existing content to sign it."
      )

  @doc "Why a rotation or a deletion is refused (`KilnCMS.Provenance.Errors.SigningKeyRefused`)."
  @spec refusal(SigningKeyRefused.reason()) :: String.t()
  def refusal(:disabled),
    do: gettext("Content signing is off, so no key can be rotated.")

  def refusal(:mounted),
    do:
      gettext(
        "A mounted key can't be rotated here, and a new stored key would not sign while one is mounted. To replace it, mount another key and restart."
      )

  def refusal(:unsupported), do: unsupported()
  def refusal(:missing), do: gettext("There is no stored key to rotate yet.")

  def refusal(:not_active),
    do:
      gettext(
        "Nothing was changed: the key this page was showing is no longer the one in use. It may have been rotated already."
      )

  def refusal(:active), do: gettext("This key is in use. Rotate it before you forget it.")

  def refusal(:opens),
    do: gettext("This key still opens, and checking what it signed may need it. It was kept.")

  def refusal(:mismatch),
    do:
      gettext(
        "This key's row was changed outside Kiln, so it was kept. Find out what changed it."
      )

  def refusal(_unavailable),
    do:
      gettext(
        "The database could not be read or written. Check which key is in use before you try again."
      )

  defp unsupported,
    do:
      gettext(
        "This server can't use ML-DSA-65 keys: that needs Erlang/OTP 29.2 on OpenSSL 3.5, which the official image has."
      )

  defp unavailable, do: gettext("The stored key could not be read from the database just now.")
end
