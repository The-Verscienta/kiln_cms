defmodule KilnCMS.Security.UpdaterCredentialTest do
  @moduledoc """
  `KilnCMS.Security.UpdaterCredential` and `KilnCMS.Security.UpdaterAuth`
  (ADR 0121): the token and what is stored of it, the lifetime, the
  networks, revoking, the note of use, what a presented token signs in as,
  and who may do each.

  `async: false`: one test declares a console host, which is
  `Application.put_env` (`KilnCMS.ConsoleOriginHelpers`).
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.Test.Upgrades

  alias KilnCMS.Security
  alias KilnCMS.Security.Updater
  alias KilnCMS.Security.UpdaterAuth
  alias KilnCMS.Security.UpdaterCredential

  @moduletag :capture_log

  @types [
    :updater_credential_minted,
    :updater_credential_revoked,
    :updater_credential_network_refused
  ]

  defp in_days(days), do: DateTime.add(DateTime.utc_now(), days, :day)

  defp mint(attrs), do: mint_as(attrs, user(:admin))

  # `actor` as given, `nil` included.
  defp mint_as(attrs, actor) do
    %{name: "host updater", expires_at: in_days(30)}
    |> Map.merge(attrs)
    |> Security.mint_updater_credential(actor: actor)
  end

  defp stored_count,
    do: KilnCMS.Repo.query!("SELECT count(*) FROM updater_credentials").rows |> hd() |> hd()

  defp credential_event_counts do
    for type <- @types, count = length(events(type)), count > 0, into: %{}, do: {type, count}
  end

  describe "the token" do
    test "is returned once, and only its hash is stored" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      token = token(credential)

      assert token =~ ~r/\Akilnup_[0-9a-f]{8}_[a-z2-7]{52}\z/
      stored = stored_credential(credential)
      assert stored.token_hash == :crypto.hash(:sha256, token)
      assert stored.token_hash == UpdaterCredential.hash_token(token)

      # Not in any column as text.
      %{rows: [row]} =
        KilnCMS.Repo.query!("SELECT to_jsonb(c)::text FROM updater_credentials c")

      refute hd(row) =~ token
      refute hd(row) =~ token |> String.split("_") |> List.last()

      # Reading it again does not hand the token out.
      again = Security.get_updater_credential!(credential.id, actor: admin)
      assert Ash.Resource.get_metadata(again, :plaintext_token) == nil
    end

    test "never starts with the API key prefix, and holds 32 random bytes" do
      token = token(credential!())

      refute String.starts_with?(token, KilnCMS.Accounts.ApiKey.prefix() <> "_")
      assert String.starts_with?(token, UpdaterAuth.token_prefix())
      assert KilnCMSWeb.Plugs.ApiKeyAuth.presented_key(bearer_conn(token)) == :error

      secret = token |> String.split("_") |> List.last()
      assert {:ok, bytes} = Base.decode32(secret, case: :lower, padding: false)
      assert byte_size(bytes) == 32
    end

    test "the prefix shown is the start of the token and no part of the secret" do
      credential = credential!()
      token = token(credential)
      [_kilnup, shown, secret] = String.split(token, "_")

      assert credential.token_prefix == "kilnup_" <> shown
      assert String.starts_with?(token, credential.token_prefix <> "_")
      refute secret =~ shown
    end

    test "two mints differ" do
      first = credential!()
      second = credential!()

      assert token(first) != token(second)
      assert first.token_prefix != second.token_prefix
    end

    test "no read returns the hash" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      hash = stored_credential(credential).token_hash

      reads = [
        Security.get_updater_credential!(credential.id, actor: admin),
        hd(Security.list_updater_credentials!(actor: admin)),
        Security.live_updater_credential_by_token_hash!(hash, actor: Security.upgrades_system())
      ]

      for read <- reads do
        assert read.id == credential.id
        refute read.token_hash == hash
        refute is_binary(read.token_hash)
      end
    end

    test "a mint takes a name, an expiry and networks, and nothing else" do
      for extra <- [
            %{token_hash: <<1>>},
            %{token_prefix: "kilnup_aaaaaaaa"},
            %{revoked_at: DateTime.utc_now()},
            %{last_used_at: DateTime.utc_now()},
            %{user_id: Ash.UUID.generate()}
          ] do
        assert {:error, %Ash.Error.Invalid{}} = mint(extra)
      end

      assert stored_count() == 0
    end

    test "the name is required and bounded" do
      assert {:error, %Ash.Error.Invalid{}} = mint(%{name: nil})
      assert {:error, %Ash.Error.Invalid{}} = mint(%{name: ""})

      assert {:error, %Ash.Error.Invalid{}} =
               mint(%{name: String.duplicate("n", KilnCMS.Limits.line() + 1)})

      assert {:ok, _credential} = mint(%{name: String.duplicate("n", KilnCMS.Limits.line())})
    end
  end

  describe "the lifetime" do
    test "an expiry is required, in the future, and at most a year away" do
      assert UpdaterCredential.max_ttl_days() == 365

      assert {:error, %Ash.Error.Invalid{}} =
               Security.mint_updater_credential(%{name: "none"}, actor: user(:admin))

      assert {:error, %Ash.Error.Invalid{}} = mint(%{expires_at: nil})
      assert {:error, %Ash.Error.Invalid{}} = mint(%{expires_at: in_days(-1)})
      assert {:error, %Ash.Error.Invalid{}} = mint(%{expires_at: DateTime.utc_now()})
      assert {:error, %Ash.Error.Invalid{}} = mint(%{expires_at: in_days(366)})
      assert {:error, %Ash.Error.Invalid{}} = mint(%{expires_at: in_days(3650)})
      assert stored_count() == 0

      assert {:ok, _credential} = mint(%{expires_at: in_days(1)})
      assert {:ok, _credential} = mint(%{expires_at: in_days(365)})
    end

    test "an expired credential signs in as nothing, on the database's clock" do
      credential = credential!()
      assert {:ok, %Updater{}} = UpdaterAuth.authenticate(token(credential), {192, 0, 2, 1})

      credential_time!(credential, "expires_at", -1)
      assert UpdaterAuth.authenticate(token(credential), {192, 0, 2, 1}) == :error

      credential_time!(credential, "expires_at", 3600)
      assert {:ok, %Updater{}} = UpdaterAuth.authenticate(token(credential), {192, 0, 2, 1})
    end
  end

  describe "the networks" do
    test "are stored one spelling per entry, as an API key's" do
      assert {:ok, credential} =
               mint(%{allowed_cidrs: [" 203.0.113.7 ", "203.0.113.7/32", "2001:DB8::/48"]})

      assert credential.allowed_cidrs == ["203.0.113.7/32", "2001:db8::/48"]
      assert credential!().allowed_cidrs == []
    end

    test "an entry that is no network, too broad or loopback is refused" do
      for bad <- [["not-an-address"], ["0.0.0.0/0"], ["10.0.0.0/7"], ["127.0.0.1"], ["::1"]] do
        assert {:error, %Ash.Error.Invalid{} = error} = mint(%{allowed_cidrs: bad})
        assert Enum.any?(error.errors, &(&1.field == :allowed_cidrs)), inspect(bad)
      end

      assert stored_count() == 0
    end

    test "at most a hundred entries" do
      assert UpdaterCredential.max_allowed_cidrs() == 100
      entries = fn n -> for i <- 1..n, do: "198.51.#{div(i, 250)}.#{rem(i, 250)}/32" end

      assert {:error, %Ash.Error.Invalid{}} = mint(%{allowed_cidrs: entries.(101)})
      assert {:ok, credential} = mint(%{allowed_cidrs: entries.(100)})
      assert length(credential.allowed_cidrs) == 100
    end

    test "a bound credential signs in from inside them and from nowhere else" do
      credential = credential!(%{allowed_cidrs: ["203.0.113.0/24", "2001:db8::/48"]})
      token = token(credential)

      assert {:ok, %Updater{}} = UpdaterAuth.authenticate(token, {203, 0, 113, 9})

      assert {:ok, %Updater{}} =
               UpdaterAuth.authenticate(token, {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1})

      assert UpdaterAuth.authenticate(token, {203, 0, 114, 9}) == :error
      assert UpdaterAuth.authenticate(token, {0x2001, 0xDB9, 0, 0, 0, 0, 0, 1}) == :error
      # An address nobody could resolve is outside every network.
      assert UpdaterAuth.authenticate(token, nil) == :error
    end

    test "an unbound credential signs in from anywhere, an unknown address included" do
      token = token(credential!())

      assert {:ok, %Updater{}} = UpdaterAuth.authenticate(token, {203, 0, 114, 9})
      assert {:ok, %Updater{}} = UpdaterAuth.authenticate(token, nil)
    end

    test "a refusal by network is recorded once per window, and is no use" do
      credential = credential!(%{name: "bound", allowed_cidrs: ["203.0.113.0/24"]})
      request = %{ip: "198.51.100.4", user_agent: "kiln-updater/1"}

      for _n <- 1..3 do
        assert UpdaterAuth.authenticate(token(credential), {198, 51, 100, 4}, request) == :error
      end

      assert [event] = events(:updater_credential_network_refused)
      assert event.target_type == "updater_credential"
      assert event.target_id == credential.id
      assert event.metadata == %{"name" => "bound"}
      assert event.ip == "198.51.100.4"
      assert event.actor_id == nil

      assert stored_credential(credential).last_used_at == nil
    end
  end

  describe "revoke" do
    test "ends the credential at once, and is recorded with who did it" do
      admin = user(:admin)
      credential = credential!(%{name: "to revoke"}, admin)
      assert {:ok, %Updater{}} = UpdaterAuth.authenticate(token(credential), nil)

      assert {:ok, revoked} = Security.revoke_updater_credential(credential, actor: admin)
      assert %DateTime{} = revoked.revoked_at
      assert UpdaterAuth.authenticate(token(credential), nil) == :error

      assert [event] = events(:updater_credential_revoked)
      assert event.actor_id == admin.id
      assert event.target_id == credential.id
      assert event.metadata == %{"name" => "to revoke"}
    end

    test "twice changes nothing and records one event, from a stale copy too" do
      admin = user(:admin)
      credential = credential!(%{}, admin)

      assert {:ok, first} = Security.revoke_updater_credential(credential, actor: admin)
      was = stored_credential(credential).revoked_at

      # Once from the fresh row, once from the copy that still says "live".
      assert {:ok, second} = Security.revoke_updater_credential(first, actor: admin)
      assert {:ok, third} = Security.revoke_updater_credential(credential, actor: user(:admin))

      assert DateTime.compare(second.revoked_at, first.revoked_at) == :eq
      assert DateTime.compare(third.revoked_at, first.revoked_at) == :eq
      assert stored_credential(credential).revoked_at == was
      assert length(events(:updater_credential_revoked)) == 1
    end

    test "a revoke whose event cannot be written does not revoke" do
      admin = user(:admin)
      credential = credential!(%{}, admin)

      assert {:error, _error} =
               Security.with_actor(nil, fn ->
                 Security.revoke_updater_credential(credential, actor: admin)
               end)

      assert stored_credential(credential).revoked_at == nil
      assert {:ok, %Updater{}} = UpdaterAuth.authenticate(token(credential), nil)
    end
  end

  describe "a claim judges its credential again, under the request's lock" do
    defp claim(request, updater, id \\ claim_id()),
      do: Security.claim_upgrade_request(request, %{claim_id: id}, actor: updater)

    defp refusal({:error, error}),
      do: KilnCMS.Security.Errors.UpgradeRequestRefused.reason(error)

    test "a credential revoked, expired or never minted claims nothing: the request stays pending" do
      admin = user(:admin)
      revoked = credential!(%{}, admin)
      Security.revoke_updater_credential!(revoked, actor: admin)
      expired = credential_time!(credential!(%{}, admin), "expires_at", -1)
      request = request!("1.18.2", admin)
      before = stored(request)

      for id <- [revoked.id, expired.id, Ash.UUID.generate()] do
        assert refusal(claim(request, Updater.new(id))) == :credential_not_live
      end

      assert stored(request) == before
      assert events(:upgrade_request_claimed) == []

      # A live one still claims it.
      assert {:ok, %{state: :claimed}} = claim(request, Updater.new(credential!(%{}, admin).id))
    end

    test "the same claim again from a credential no longer live is refused too" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      updater = Updater.new(credential.id)
      id = claim_id()
      {:ok, claimed} = claim(request!("1.18.2", admin), updater, id)
      assert {:ok, _same} = claim(claimed, updater, id)

      # Expired, not revoked: a revoke would have released the claim.
      credential_time!(credential, "expires_at", -1)

      assert refusal(claim(claimed, updater, id)) == :credential_not_live
      assert stored(claimed).state == "claimed"
      assert length(events(:upgrade_request_claimed)) == 1
    end

    test "a request that is not open is refused as that, whatever the credential" do
      admin = user(:admin)
      request = Security.cancel_upgrade_request!(request!("1.18.2", admin), actor: admin)

      assert refusal(claim(request, Updater.new(Ash.UUID.generate()))) == :not_open
    end

    test "a read of the credential that is refused fails the claim" do
      updater = updater()
      request = request!()

      assert {:error, _error} =
               Security.with_upgrades_actor(nil, fn -> claim(request, updater) end)

      assert stored(request).state == "pending"
      assert {:ok, %{state: :claimed}} = claim(request, updater)
    end

    test "nobody but the upgrades system actor asks whether a credential is live" do
      credential = credential!()

      for actor <- [user(:admin), Updater.new(credential.id), user(:editor), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.live_updater_credential(credential.id,
                   actor: actor,
                   authorize_with: :error
                 )
      end
    end
  end

  describe "a revoke releases the request its credential claimed" do
    test "at once, whatever is left of the claim, and a new request can be made" do
      admin = user(:admin)
      credential = credential!(%{name: "stolen"}, admin)
      request = claimed!(Updater.new(credential.id), "1.18.2")

      # Claimed and open: an admin cannot cancel it, and nothing new fits.
      assert {:error, _refused} = Security.cancel_upgrade_request(request, actor: admin)

      assert {:error, _refused} =
               Security.request_upgrade(%{target_version: "1.18.3"}, actor: admin)

      assert {:ok, _revoked} = Security.revoke_updater_credential(credential, actor: admin)

      assert stored(request).state == "expired"
      assert Security.open_upgrade_request!(actor: admin) == nil
      assert %{state: :pending} = request!("1.18.3", admin)

      assert [event] = events(:upgrade_request_expired)
      assert event.target_id == request.id
      assert event.actor_id == nil

      assert event.metadata == %{
               "target_version" => "1.18.2",
               "was" => "claimed",
               "reason" => "credential_revoked"
             }

      assert length(events(:updater_credential_revoked)) == 1
    end

    test "a claim whose time already ran out is released too" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      request = time_out!(claimed!(Updater.new(credential.id)))

      assert {:ok, _revoked} = Security.revoke_updater_credential(credential, actor: admin)
      assert stored(request).state == "expired"
      assert [%{metadata: %{"reason" => "credential_revoked"}}] = events(:upgrade_request_expired)
    end

    test "a request another credential claimed is untouched" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      other = credential!(%{name: "the real updater"}, admin)
      request = claimed!(Updater.new(other.id))
      before = stored(request)

      assert {:ok, _revoked} = Security.revoke_updater_credential(credential, actor: admin)

      assert stored(request) == before
      assert events(:upgrade_request_expired) == []
    end

    test "a pending request is untouched" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      request = request!("1.18.2", admin)
      before = stored(request)

      assert {:ok, _revoked} = Security.revoke_updater_credential(credential, actor: admin)

      assert stored(request) == before
      assert events(:upgrade_request_expired) == []
    end

    test "a second revoke releases nothing and records nothing more" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      claimed!(Updater.new(credential.id))

      assert {:ok, revoked} = Security.revoke_updater_credential(credential, actor: admin)
      counts = credential_event_counts()
      assert length(events(:upgrade_request_expired)) == 1

      # Out of band, a request that again names the revoked credential: a
      # repeat revoke must not look for it.
      again = request!("1.18.3", admin)

      KilnCMS.Repo.query!(
        "UPDATE upgrade_requests SET state = 'claimed', claim_id = $1, " <>
          "claimed_by_credential_id = $2 WHERE id = $3",
        [claim_id(), Ecto.UUID.dump!(credential.id), Ecto.UUID.dump!(again.id)]
      )

      assert {:ok, _same} = Security.revoke_updater_credential(revoked, actor: admin)
      assert {:ok, _same} = Security.revoke_updater_credential(credential, actor: admin)

      assert stored(again).state == "claimed"
      assert credential_event_counts() == counts
      assert length(events(:upgrade_request_expired)) == 1
    end

    # `Security.with_upgrades_actor(nil, ...)` takes away the actor the
    # release runs as, so the locked read is refused.
    test "a release that fails does not revoke: neither commits" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      request = claimed!(Updater.new(credential.id))
      before = stored(request)

      assert {:error, _error} =
               Security.with_upgrades_actor(nil, fn ->
                 Security.revoke_updater_credential(credential, actor: admin)
               end)

      assert stored_credential(credential).revoked_at == nil
      assert stored(request) == before
      assert events(:updater_credential_revoked) == []
      assert events(:upgrade_request_expired) == []

      # With the actor back, both go through.
      assert {:ok, _revoked} = Security.revoke_updater_credential(credential, actor: admin)
      assert stored(request).state == "expired"
    end

    test "nobody but the upgrades system actor releases, and only the claim's own credential" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      updater = Updater.new(credential.id)
      request = claimed!(updater)
      arguments = %{credential_id: credential.id}

      for actor <- [admin, updater, user(:editor), nil, KilnCMS.SystemActor.new(:security)] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.release_upgrade_request(request, arguments, actor: actor)
      end

      system = Security.upgrades_system()

      assert {:error, %Ash.Error.Invalid{}} =
               Security.release_upgrade_request(
                 request,
                 %{credential_id: Ash.UUID.generate()},
                 actor: system
               )

      assert stored(request).state == "claimed"

      assert {:ok, %{state: :expired}} =
               Security.release_upgrade_request(request, arguments, actor: system)
    end
  end

  describe "the mint event" do
    test "names who minted it, the name and how many networks, never the token" do
      admin = user(:admin)

      credential =
        credential!(%{name: "prod host", allowed_cidrs: ["203.0.113.7", "203.0.113.8"]}, admin)

      assert [event] = events(:updater_credential_minted)
      assert event.actor_id == admin.id
      assert event.target_type == "updater_credential"
      assert event.target_id == credential.id
      assert event.metadata == %{"name" => "prod host", "cidrs" => 2}

      text = inspect(Map.from_struct(event), limit: :infinity)
      refute text =~ token(credential)
      refute text =~ "203.0.113"
    end

    test "a mint whose event cannot be written stores nothing" do
      assert {:error, _error} = Security.with_actor(nil, fn -> mint(%{}) end)
      assert stored_count() == 0
    end
  end

  describe "the note of use" do
    test "is best-effort: a write that fails, raises or exits still signs the updater in" do
      credential = credential!()
      token = token(credential)

      touches = [
        fn _credential -> {:error, %Ash.Error.Unknown{}} end,
        fn _credential -> raise DBConnection.ConnectionError, "connection not available" end,
        fn _credential -> exit(:timeout) end,
        fn _credential -> :not_an_answer end
      ]

      for touch <- touches do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert {:ok, %Updater{credential_id: id}} =
                     UpdaterAuth.authenticate(token, nil, %{}, touch)

            assert id == credential.id
          end)

        assert log =~ "Updater credential last-use write failed"
        refute log =~ token
        refute log =~ credential.id
      end

      assert stored_credential(credential).last_used_at == nil
    end

    test "is written by the first use, then at most once a minute" do
      assert UpdaterCredential.touch_interval_seconds() == 60
      credential = credential!()
      token = token(credential)
      assert stored_credential(credential).last_used_at == nil

      assert {:ok, _updater} = UpdaterAuth.authenticate(token, nil)
      first = stored_credential(credential).last_used_at
      assert %NaiveDateTime{} = first

      for _n <- 1..5, do: assert({:ok, _updater} = UpdaterAuth.authenticate(token, nil))
      assert stored_credential(credential).last_used_at == first

      # 59 seconds on: still inside the minute.
      credential_time!(credential, "last_used_at", -59)
      inside = stored_credential(credential).last_used_at
      assert {:ok, _updater} = UpdaterAuth.authenticate(token, nil)
      assert stored_credential(credential).last_used_at == inside

      # Past it: written again.
      credential_time!(credential, "last_used_at", -61)
      past = stored_credential(credential).last_used_at
      assert {:ok, _updater} = UpdaterAuth.authenticate(token, nil)
      assert NaiveDateTime.after?(stored_credential(credential).last_used_at, past)
    end

    test "the action's own filter holds for a caller with a stale copy" do
      credential = credential!()
      system = Security.upgrades_system()

      assert {:ok, touched} =
               Security.touch_updater_credential_last_used(credential, actor: system)

      at = stored_credential(credential).last_used_at
      assert %DateTime{} = touched.last_used_at

      # `credential` still says "never used": the row says otherwise.
      assert {:error, %Ash.Error.Invalid{}} =
               Security.touch_updater_credential_last_used(credential, actor: system)

      assert stored_credential(credential).last_used_at == at
    end

    test "a revoked credential is never noted" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      Security.revoke_updater_credential!(credential, actor: admin)

      assert {:error, %Ash.Error.Invalid{}} =
               Security.touch_updater_credential_last_used(credential,
                 actor: Security.upgrades_system()
               )

      assert stored_credential(credential).last_used_at == nil
    end

    test "records no event, and neither does signing in" do
      credential = credential!()
      before = credential_event_counts()

      for _n <- 1..3, do: UpdaterAuth.authenticate(token(credential), nil)
      assert credential_event_counts() == before
    end
  end

  describe "what a presented token signs in as" do
    test "the updater, with the credential's id and nothing of a person" do
      credential = credential!()

      assert {:ok, %Updater{} = updater} = UpdaterAuth.authenticate(token(credential), nil)
      assert updater == Updater.new(credential.id)
      refute Map.has_key?(updater, :id)
      refute Map.has_key?(updater, :role)
    end

    test "anything that is no live token signs in as nothing, and records nothing" do
      credential = credential!()
      token = token(credential)
      before = credential_event_counts()

      for bad <- [
            nil,
            "",
            42,
            "kilnup_",
            "kilnup_deadbeef_" <> String.duplicate("a", 52),
            String.upcase(token),
            token <> "a",
            String.slice(token, 0..-2//1),
            " " <> token,
            String.replace_prefix(token, "kilnup_", "kiln_"),
            token <> String.duplicate("a", 200),
            credential.token_prefix,
            credential.id
          ] do
        assert UpdaterAuth.authenticate(bad, nil) == :error, "admitted #{inspect(bad)}"
      end

      assert credential_event_counts() == before
      assert stored_credential(credential).last_used_at == nil
    end

    test "a lookup that is refused raises: it is no verdict on the token" do
      token = token(credential!())

      assert_raise Ash.Error.Forbidden, fn ->
        Security.with_upgrades_actor(nil, fn -> UpdaterAuth.authenticate(token, nil) end)
      end
    end
  end

  describe "who may do what" do
    test "a platform admin mints, lists, reads and revokes" do
      admin = user(:admin)

      assert Security.can_mint_updater_credential?(admin, %{
               name: "x",
               expires_at: in_days(1)
             })

      credential = credential!(%{}, admin)

      assert {:ok, [_one]} =
               Security.list_updater_credentials(actor: admin, authorize_with: :error)

      assert {:ok, %UpdaterCredential{}} =
               Security.get_updater_credential(credential.id,
                 actor: admin,
                 authorize_with: :error
               )

      assert Security.can_revoke_updater_credential?(admin, credential)
    end

    test "a platform admin may not look one up by hash or note its use" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      hash = stored_credential(credential).token_hash

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.live_updater_credential_by_token_hash(hash,
                 actor: admin,
                 authorize_with: :error
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.touch_updater_credential_last_used(credential, actor: admin)

      assert stored_credential(credential).last_used_at == nil
    end

    test "nobody else mints, reads, revokes, looks up or notes: a site admin, an editor, a viewer, a key, no one, the updater, another subsystem" do
      credential = credential!()
      hash = stored_credential(credential).token_hash

      refused =
        others() ++
          [
            updater: updater(Ash.UUID.generate()),
            own_updater: Updater.new(credential.id),
            read_key: api_key_actor(:admin, :read),
            draft_write_key: api_key_actor(:admin, :draft_write),
            read_write_key: api_key_actor(:admin, :read_write)
          ]

      for {who, actor} <- refused do
        refute Security.can_mint_updater_credential?(actor, %{
                 name: "x",
                 expires_at: in_days(1)
               }),
               "#{who} may mint"

        assert {:error, %Ash.Error.Forbidden{}} = mint_as(%{}, actor), "#{who} minted"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.list_updater_credentials(actor: actor, authorize_with: :error),
               "#{who} listed"

        assert Security.list_updater_credentials!(actor: actor) == [], "#{who} listed"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.get_updater_credential(credential.id,
                   actor: actor,
                   authorize_with: :error
                 ),
               "#{who} read"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.revoke_updater_credential(credential, actor: actor),
               "#{who} revoked"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.live_updater_credential_by_token_hash(hash,
                   actor: actor,
                   authorize_with: :error
                 ),
               "#{who} looked one up"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.touch_updater_credential_last_used(credential, actor: actor),
               "#{who} noted a use"
      end

      assert stored_count() == 1
      stored = stored_credential(credential)
      assert stored.revoked_at == nil
      assert stored.last_used_at == nil
      assert events(:updater_credential_revoked) == []
    end

    test "the upgrades system actor looks one up and notes its use, and nothing else" do
      system = Security.upgrades_system()
      credential = credential!()
      hash = stored_credential(credential).token_hash

      assert {:ok, %UpdaterCredential{}} =
               Security.live_updater_credential_by_token_hash(hash,
                 actor: system,
                 authorize_with: :error
               )

      assert {:ok, _touched} =
               Security.touch_updater_credential_last_used(credential, actor: system)

      assert {:ok, %UpdaterCredential{} = by_id} =
               Security.live_updater_credential(credential.id,
                 actor: system,
                 authorize_with: :error
               )

      assert by_id.id == credential.id
      assert %Ash.NotLoaded{} = by_id.token_hash

      refute Security.can_mint_updater_credential?(system, %{name: "x", expires_at: in_days(1)})
      assert {:error, %Ash.Error.Forbidden{}} = mint_as(%{}, system)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.list_updater_credentials(actor: system, authorize_with: :error)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.get_updater_credential(credential.id,
                 actor: system,
                 authorize_with: :error
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.revoke_updater_credential(credential, actor: system)
    end

    test "the lookup finds only a live credential, by its whole hash" do
      system = Security.upgrades_system()
      admin = user(:admin)
      credential = credential!(%{}, admin)
      hash = stored_credential(credential).token_hash
      lookup = &Security.live_updater_credential_by_token_hash!(&1, actor: system)

      assert lookup.(hash).id == credential.id
      assert lookup.(binary_part(hash, 0, 31)) == nil
      assert lookup.(:crypto.hash(:sha256, "kilnup_other")) == nil

      credential_time!(credential, "expires_at", -1)
      assert lookup.(hash) == nil

      credential_time!(credential, "expires_at", 3600)
      Security.revoke_updater_credential!(credential, actor: admin)
      assert lookup.(hash) == nil
    end
  end

  describe "under a shared console origin" do
    setup do
      KilnCMS.OrgFixtures.org("updater-credential-second")
      :ok
    end

    test "a platform admin may not mint a credential, and may still revoke one" do
      admin = user(:admin)

      credential =
        KilnCMS.ConsoleOriginHelpers.declare_console_host()
        |> then(fn :ok -> credential!(%{}, admin) end)

      KilnCMS.ConsoleOriginHelpers.forget_console_host()

      refute Security.can_mint_updater_credential?(admin, %{name: "x", expires_at: in_days(1)})
      assert {:error, %Ash.Error.Forbidden{}} = mint_as(%{}, admin)

      assert {:ok, %UpdaterCredential{revoked_at: %DateTime{}}} =
               Security.revoke_updater_credential(credential, actor: admin)
    end
  end

  defp bearer_conn(token) do
    Plug.Test.conn(:get, "/")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
  end
end
