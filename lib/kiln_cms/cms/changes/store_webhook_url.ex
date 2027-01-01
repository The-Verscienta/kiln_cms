defmodule KilnCMS.CMS.Changes.StoreWebhookUrl do
  @moduledoc """
  How an update of a `KilnCMS.CMS.WebhookEndpoint` stores a submitted URL
  (#2794): encrypted, and with the plaintext column from before cleared in the
  same `UPDATE`.

  An update that submits no URL touches neither column. The plaintext may be one
  a node of the previous release wrote a moment ago, and clearing it unmoved
  would lose it.

  ## Why the row is read again under a lock

  Ash drops a change that equals the record in hand. During a rolling deploy the
  record may be older than the row: a node of the previous release re-points an
  endpoint from A to B by writing the plaintext column alone, and the ciphertext
  still says A. An admin who then submits A would have both changes dropped (A
  equals A, and an empty plaintext column equals an empty one), and B would stay
  live. So the two URL columns are read `FOR UPDATE` into the record first, and
  both changes are judged against what the row holds.

  Only those two, and the secret (below). `active` and `events` stay as the caller read them:
  `KilnCMS.Security.Changes.RecordWebhookEndpointChange` records what the write
  changed, not what somebody else did meanwhile.

  ## A Slack endpoint's lost secret

  The signing secret is encrypted under the same key as the URL, so losing the
  key loses both. Other endpoints get a new secret from `:rotate_secret`, which
  refuses a Slack one: Slack checks no signature. Deliveries still sign with it,
  and are refused without it. So a URL saved on a Slack endpoint whose secret
  does not open replaces the secret too.

  A blank URL is refused. On an endpoint whose URL can't be read it would
  otherwise equal the `nil` in hand and "save".
  """
  use Ash.Resource.Change

  import Ecto.Query, only: [from: 2]

  alias Ash.Error.Changes.Required
  alias KilnCMS.CMS.WebhookEndpoint

  @impl true
  def change(changeset, _opts, _context) do
    if submitted?(changeset), do: store(changeset), else: changeset
  end

  @doc "Whether this write was given a URL, equal to the stored one or not."
  @spec submitted?(Ash.Changeset.t()) :: boolean()
  def submitted?(changeset) do
    Map.has_key?(changeset.params, :url) or Map.has_key?(changeset.params, "url") or
      Ash.Changeset.changing_attribute?(changeset, :url)
  end

  @doc """
  The URL the endpoint had before this write, given the record it returned. A
  write that was given no URL changed none, whatever the caller's copy says.
  """
  @spec url_before(Ash.Changeset.t(), struct()) :: String.t() | nil
  def url_before(changeset, returned) do
    WebhookEndpoint.url(if submitted?(changeset), do: changeset.data, else: returned)
  end

  defp store(changeset) do
    case submitted_url(changeset) do
      {:ok, url} when is_binary(url) ->
        Ash.Changeset.before_action(changeset, &write(&1, url))

      {:ok, nil} ->
        Ash.Changeset.add_error(
          changeset,
          Required.exception(field: :url, type: :attribute, resource: WebhookEndpoint)
        )

      # Ash has already put the cast error on the changeset.
      :error ->
        changeset
    end
  end

  @doc """
  The URL this write was given, cast, also where Ash dropped the change as equal
  to the record. `:error` when it does not cast. Only for a write that was given
  one (`submitted?/1`).
  """
  @spec submitted_url(Ash.Changeset.t()) :: {:ok, String.t() | nil} | :error
  def submitted_url(changeset) do
    case Ash.Changeset.fetch_change(changeset, :url) do
      {:ok, url} ->
        {:ok, url}

      :error ->
        %{type: type, constraints: constraints} =
          Ash.Resource.Info.attribute(WebhookEndpoint, :url)

        param = Map.get(changeset.params, :url, Map.get(changeset.params, "url"))

        with {:ok, cast} <- Ash.Type.cast_input(type, param, constraints),
             {:ok, url} <- Ash.Type.apply_constraints(type, cast, constraints) do
          {:ok, url}
        else
          _invalid -> :error
        end
    end
  end

  defp write(changeset, url) do
    id = changeset.data.id

    row =
      KilnCMS.Repo.one(
        from(e in WebhookEndpoint,
          where: e.id == ^id,
          lock: "FOR UPDATE",
          select: %{
            url: e.url,
            legacy_url: e.legacy_url,
            secret_encrypted: e.secret_encrypted
          }
        )
      )

    # Gone: the update finds no row either, and says so.
    data = if row, do: struct(changeset.data, row), else: changeset.data

    %{changeset | data: data}
    |> Ash.Changeset.force_change_attribute(:url, url)
    |> Ash.Changeset.force_change_attribute(:legacy_url, nil)
    |> replace_lost_slack_secret()
  end

  defp replace_lost_slack_secret(%{data: %{format: :slack} = endpoint} = changeset) do
    if WebhookEndpoint.secret(endpoint) do
      changeset
    else
      Ash.Changeset.force_change_attribute(
        changeset,
        :secret_encrypted,
        WebhookEndpoint.generate_encrypted_secret()
      )
    end
  end

  defp replace_lost_slack_secret(changeset), do: changeset
end
