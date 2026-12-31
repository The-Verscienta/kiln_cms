defmodule KilnCMS.Repo.Migrations.EncryptWebhookEndpointUrls do
  @moduledoc """
  Webhook endpoint URLs encrypted at rest (#2794), **step 1 of 3** (expand):

    1. *this migration* adds the nullable `url_encrypted`, relaxes `url` to
       nullable, and fills `url_encrypted` from it. `url` keeps its value: nodes
       of the previous release read it until the deploy is over.
       `KilnCMS.Webhooks.UrlBackfill` clears it ten minutes after boot.
    2. the next release stops reading `url`.
    3. the one after drops `url` and makes `url_encrypted` required.

  The schema part was generated with `mix ash.codegen`; the data steps are
  written by hand, as in `20260919191200_backfill_webhook_secret_encrypted`. The
  vault's key cache is an ETS table owned by `:plug_crypto`, which a migration
  run does not otherwise start. Neither statement may reach the query log.

  `down/0` writes each URL back where `url` is empty. It raises, and changes
  nothing, when one does not decrypt: the column is about to be dropped, and
  `url` can't be empty before this migration. Enter that endpoint's URL again
  or delete the endpoint first.
  """
  use Ecto.Migration

  import Ecto.Query

  alias KilnCMS.Keys.Vault

  @query_opts [log: false]

  def up do
    {:ok, _apps} = Application.ensure_all_started(:plug_crypto)

    alter table(:webhook_endpoints) do
      add :url_encrypted, :binary
      modify :url, :text, null: true
    end

    flush()

    from(e in "webhook_endpoints", where: not is_nil(e.url), select: {e.id, e.url})
    |> repo().all(@query_opts)
    |> Enum.each(fn {id, url} ->
      # kiln:contract-ok since v1.19.1 — Vault.encrypt/1 only computes a ciphertext; nothing v1.19.1 reads changes
      set(id, url_encrypted: Vault.encrypt(url))
    end)
  end

  def down do
    {:ok, _apps} = Application.ensure_all_started(:plug_crypto)

    # Until the column is gone: a URL saved between the read and the drop would
    # be lost, and the one it replaced written back.
    execute("LOCK TABLE webhook_endpoints IN ACCESS EXCLUSIVE MODE")
    flush()

    unreadable =
      from(e in "webhook_endpoints", where: is_nil(e.url), select: {e.id, e.url_encrypted})
      |> repo().all(@query_opts)
      |> Enum.reject(fn {id, encrypted} -> restore(id, encrypted) end)

    if unreadable != [] do
      ids = Enum.map_join(unreadable, ", ", fn {id, _} -> Ecto.UUID.load!(id) end)

      raise "these webhook endpoints' URLs do not decrypt under this SECRET_KEY_BASE, " <>
              "so they can't be written back: #{ids}. Enter their URLs again or delete them first."
    end

    alter table(:webhook_endpoints) do
      modify :url, :text, null: false
      remove :url_encrypted
    end
  end

  defp restore(id, encrypted) when is_binary(encrypted) do
    with {:ok, url} <- Vault.decrypt(encrypted), do: set(id, url: url) == :ok, else: (_ -> false)
  end

  defp restore(_id, nil), do: false

  defp set(id, values) do
    from(e in "webhook_endpoints", where: e.id == ^id)
    |> repo().update_all([set: values], @query_opts)

    :ok
  end
end
