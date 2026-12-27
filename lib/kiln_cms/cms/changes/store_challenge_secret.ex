defmodule KilnCMS.CMS.Changes.StoreChallengeSecret do
  @moduledoc """
  Encrypts a site's human-verification secret key into
  `SiteChallengeSettings.secret_encrypted`, from the `:secret_key` argument, and
  holds the provider, site key and secret to being set together.

    * a secret given — encrypt and store it;
    * none given, and the provider unchanged — keep the stored one, because the
      form never holds it to send back. A new site key alone keeps it too;
    * none given, and the provider **changed** — drop it, and ask for one. It was
      entered for the old provider, by someone who may not be the one editing;
    * a provider without a site key or a secret — refused. The widget could not
      be drawn, or nothing it answered could be checked;
    * no provider — the site key and secret go with it.

  The key is derived from `SECRET_KEY_BASE`, so rotating that makes the stored
  secret unreadable — see `docs/secrets-rotation.md`.
  `KilnCMS.Challenge.SiteSettings` then holds the site's form submissions, and
  the settings page asks for the secret again.
  """
  use Ash.Resource.Change

  alias Ash.Changeset
  alias KilnCMS.Challenge.SiteSettings

  @impl true
  def change(changeset, _opts, _context) do
    secret = present(Changeset.get_argument(changeset, :secret_key))

    case Changeset.get_attribute(changeset, :provider) do
      nil -> without_provider(changeset, secret)
      provider -> changeset |> require_site_key(secret) |> store(provider, secret)
    end
  end

  # Keys typed with no provider picked are a mistake to point out. Clearing the
  # provider of a row that has one is a decision, and the site key still in the
  # form beside it is a leftover.
  defp without_provider(changeset, secret) do
    typed_keys? = secret != nil or Changeset.get_attribute(changeset, :site_key) != nil

    if typed_keys? and is_nil(changeset.data.provider) do
      Changeset.add_error(changeset, field: :provider, message: "must be chosen for these keys")
    else
      changeset
      |> Changeset.force_change_attribute(:site_key, nil)
      |> Changeset.force_change_attribute(:secret_encrypted, nil)
    end
  end

  defp require_site_key(changeset, secret) do
    case Changeset.get_attribute(changeset, :site_key) do
      nil ->
        Changeset.add_error(changeset, field: :site_key, message: "is required for this provider")

      # The site key is printed on every page with a form.
      ^secret ->
        Changeset.add_error(changeset,
          field: :site_key,
          message: "must not be the secret key: the site key is shown to every visitor"
        )

      _key ->
        changeset
    end
  end

  defp store(changeset, provider, secret) do
    cond do
      secret != nil ->
        Changeset.force_change_attribute(
          changeset,
          :secret_encrypted,
          SiteSettings.encrypt(secret, provider)
        )

      changeset.data.provider != provider and not is_nil(changeset.data.provider) ->
        changeset
        |> Changeset.force_change_attribute(:secret_encrypted, nil)
        |> Changeset.add_error(
          field: :secret_key,
          message: "must be entered again when the provider changes"
        )

      is_nil(changeset.data.secret_encrypted) ->
        Changeset.add_error(changeset,
          field: :secret_key,
          message: "is required for this provider"
        )

      true ->
        changeset
    end
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil
end
