defmodule KilnCMS.Test.Upgrades do
  @moduledoc """
  Fixtures for one-button upgrades (ADR 0121,
  `KilnCMS.Security.UpgradeRequest` and `KilnCMS.Security.UpgradeReport`):
  the actors, a request walked to a state through the resource's own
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

  @doc "An updater actor, with a credential id of its own unless given."
  def updater(credential_id \\ Ash.UUID.generate()), do: Updater.new(credential_id)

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
