defmodule KilnCMS.Mail.Settings.Changes.GenerateDkim do
  @moduledoc """
  Generate (or, with `rotate: true`, replace) a database-provider DKIM key:
  fresh RSA-2048 PEM, sealed (`KilnCMS.Mail.KeySource`), derived public key for the TXT
  record, and a new selector so the old DNS record can stay published while
  in-transit mail signed with the old key still verifies.
  """
  use Ash.Resource.Change

  alias KilnCMS.Keys
  alias KilnCMS.Mail.KeySource
  alias KilnCMS.Provenance.GenerateMlDsaKeyWorker

  @impl true
  def change(changeset, opts, _context) do
    rotate? = Keyword.get(opts, :rotate, false)

    changeset
    |> Ash.Changeset.before_action(&generate(&1, rotate?))
    |> Ash.Changeset.after_transaction(&queue_ml_dsa_key/2)
  end

  # Its boot job gives up while the key that signs content is refused.
  defp queue_ml_dsa_key(_changeset, {:ok, _settings} = saved) do
    if Keys.content_signed_with_mail_key?(), do: GenerateMlDsaKeyWorker.enqueue()
    saved
  end

  defp queue_ml_dsa_key(_changeset, error), do: error

  defp generate(changeset, rotate?) do
    data = changeset.data

    # Any stored key, also one that can't be opened: rotating replaces that too.
    database_key? =
      data.dkim_key_provider == :database and
        KeySource.status(data) != :none

    cond do
      rotate? and !database_key? ->
        Ash.Changeset.add_error(changeset,
          field: :dkim_key_provider,
          message: "no database-stored key to rotate — generate one first"
        )

      !rotate? and database_key? ->
        Ash.Changeset.add_error(changeset,
          field: :dkim_key_provider,
          message: "a key already exists — rotate it instead"
        )

      true ->
        pem = Keys.generate_rsa_pem()
        {:ok, attributes} = KeySource.confirmed(:database, %{}, pem)

        changeset
        |> Ash.Changeset.force_change_attributes(attributes)
        |> Ash.Changeset.force_change_attribute(:dkim_selector, Keys.new_selector())
    end
  end
end
