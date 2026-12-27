defmodule KilnCMS.Test.Upgrades do
  @moduledoc """
  Fixtures for one-button upgrades (ADR 0121,
  `KilnCMS.Security.UpgradeRequest`, `KilnCMS.Security.UpgradeReport` and
  `KilnCMS.Security.UpdaterCredential`): the actors, a credential, a request
  walked to a state through the resource's own
  actions, and a request put past its time or into a state this release
  doesn't know, out of band.
  """
  alias KilnCMS.Accounts.{OrgMembership, User}
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.{Updater, UpgradeRequest}

  @doc "A user with the platform `role`."
  def user(role) do
    Ash.Seed.seed!(User, %{
      email: "upgrade-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  @doc "A platform viewer who is an admin of `org_id` (the default org)."
  def org_admin(org_id \\ KilnCMS.Accounts.default_org_id()) do
    viewer = user(:viewer)
    Ash.Seed.seed!(OrgMembership, %{organization_id: org_id, user_id: viewer.id, role: :admin})
    viewer
  end

  @doc "An account's API key with `access`, as `ApiKeyAuth` hands the actor over."
  def api_key_actor(role \\ :editor, access \\ :read), do: with_api_key(user(role), access)

  @doc "`user` as signed in with an API key of theirs with `access`."
  def with_api_key(user, access) do
    user
    |> Ash.Resource.put_metadata(:using_api_key?, true)
    |> Ash.Resource.put_metadata(:api_key, %KilnCMS.Accounts.ApiKey{access: access})
  end

  @doc "The access levels an API key can have."
  def key_accesses, do: [:read, :draft_write, :read_write]

  @doc "Everyone who is neither a platform admin nor the updater."
  def others do
    [
      org_admin: org_admin(),
      editor: user(:editor),
      viewer: user(:viewer),
      api_key: api_key_actor(),
      anonymous: nil,
      system_security: Security.system(),
      system_other: KilnCMS.SystemActor.new(:backups)
    ]
  end

  @doc """
  An updater actor. With no id it stands for a live credential minted for
  it (`credential!/2`): a claim judges the credential's row, so a made-up id
  claims nothing. Give an id to name a credential yourself, one that does
  not exist included.
  """
  def updater, do: Updater.new(credential!().id)
  def updater(credential_id), do: Updater.new(credential_id)

  @doc """
  An updater credential minted by `admin` (a new one unless given), with its
  token in `credential.__metadata__.plaintext_token`. `attrs` override the
  name, the expiry (30 days) and the networks (none).
  """
  def credential!(attrs \\ %{}, admin \\ nil) do
    %{name: "host updater", expires_at: DateTime.add(DateTime.utc_now(), 30, :day)}
    |> Map.merge(attrs)
    |> Security.mint_updater_credential!(actor: admin || user(:admin))
  end

  @doc "The token `credential!/2` returned with `credential`."
  def token(credential), do: Ash.Resource.get_metadata(credential, :plaintext_token)

  @doc "Sets a time column of the credential, out of band, `seconds` from the database's now."
  def credential_time!(%{id: id} = credential, column, seconds)
      when column in ["expires_at", "last_used_at"] and is_integer(seconds) do
    Repo.query!(
      "UPDATE updater_credentials SET #{column} = (now() AT TIME ZONE 'UTC') + " <>
        "make_interval(secs => $1) WHERE id = $2",
      [seconds, Ecto.UUID.dump!(id)]
    )

    credential
  end

  @doc "The credential's row as stored, read with no policy in the way."
  def stored_credential(%{id: id}) do
    %{rows: [[token_hash, token_prefix, revoked_at, last_used_at, expires_at]]} =
      Repo.query!(
        "SELECT token_hash, token_prefix, revoked_at, last_used_at, expires_at " <>
          "FROM updater_credentials WHERE id = $1",
        [Ecto.UUID.dump!(id)]
      )

    %{
      token_hash: token_hash,
      token_prefix: token_prefix,
      revoked_at: revoked_at,
      last_used_at: last_used_at,
      expires_at: expires_at
    }
  end

  @doc "A claim id, as the updater makes one up."
  def claim_id, do: Ash.UUID.generate()

  @doc "A pending request for `version`, asked for by `admin` (a new one unless given)."
  def request!(version \\ "1.18.2", admin \\ nil),
    do: Security.request_upgrade!(%{target_version: version}, actor: admin || user(:admin))

  @doc "A request claimed by `updater`, under a new claim id."
  def claimed!(updater, version \\ "1.18.2"),
    do:
      Security.claim_upgrade_request!(request!(version), %{claim_id: claim_id()}, actor: updater)

  @doc """
  Moves `request`'s `expires_at` a minute into the database's past, out of
  band: its time has run out, and its state is as it was.
  """
  def time_out!(%UpgradeRequest{id: id} = request) do
    Repo.query!(
      "UPDATE upgrade_requests SET expires_at = (now() AT TIME ZONE 'UTC') - interval '1 minute' " <>
        "WHERE id = $1",
      [Ecto.UUID.dump!(id)]
    )

    request
  end

  @doc "Sets a column of the row to `text`, out of band: what a newer release wrote."
  def from_newer_release!(%{id: id} = record, table, column, text)
      when table in ["upgrade_requests", "upgrade_reports"] and
             column in ["state", "outcome", "reason", "trigger"] do
    Repo.query!("UPDATE #{table} SET #{column} = $1 WHERE id = $2", [text, Ecto.UUID.dump!(id)])
    record
  end

  @doc "The row as stored: state, times and claim, read with no policy in the way."
  def stored(%UpgradeRequest{id: id}) do
    %{rows: [[state, expires_at, updated_at, claim_id]]} =
      Repo.query!(
        "SELECT state, expires_at, updated_at, claim_id FROM upgrade_requests WHERE id = $1",
        [Ecto.UUID.dump!(id)]
      )

    %{state: state, expires_at: expires_at, updated_at: updated_at, claim_id: claim_id}
  end

  @doc "The instance security log's events of `type`, oldest first."
  def events(type) do
    Security.list_instance_events!(%{type: type}, actor: user(:admin), page: false)
    |> Enum.reverse()
  end

  @doc "Every upgrade event type in the instance log, with how many of each."
  def event_counts do
    for type <- upgrade_types(), count = length(events(type)), count > 0, into: %{} do
      {type, count}
    end
  end

  @doc "The instance event types this feature records."
  def upgrade_types do
    [
      :upgrade_requested,
      :upgrade_request_cancelled,
      :upgrade_request_claimed,
      :upgrade_request_closed,
      :upgrade_request_expired,
      :upgrade_report_received
    ]
  end
end
