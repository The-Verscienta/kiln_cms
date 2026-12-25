defmodule KilnCMS.Security.UpgradeRequestTest do
  @moduledoc """
  `KilnCMS.Security.UpgradeRequest` (ADR 0121): what a request may name, the
  one slot, the claim, the ways a request ends, and who may do each.

  `async: false`: there is one open request for the installation (a unique
  index), so two tests' uncommitted inserts would wait on each other; and
  one test sets the pending time with `Application.put_env`.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.Test.Upgrades

  alias KilnCMS.Security
  alias KilnCMS.Security.Errors.UpgradeRequestRefused
  alias KilnCMS.Security.Updater
  alias KilnCMS.Security.UpgradeRequest
  alias KilnCMS.Security.UpgradeRequestSweepWorker
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log

  defp refused(result) do
    assert {:error, error} = result
    UpgradeRequestRefused.reason(error)
  end

  defp claim(request, updater, id \\ claim_id()),
    do: Security.claim_upgrade_request(request, %{claim_id: id}, actor: updater)

  defp seconds_left(request), do: DateTime.diff(request.expires_at, request.inserted_at)

  # Puts the pending time back as config/config.exs set it.
  defp restore_pending_ttl do
    was = Application.fetch_env!(:kiln_cms, :upgrade_request_pending_ttl_s)
    on_exit(fn -> Application.put_env(:kiln_cms, :upgrade_request_pending_ttl_s, was) end)
  end

  describe "the version" do
    test "a final version is accepted" do
      for version <- ["1.18.2", "0.0.1", "10.20.300"] do
        request = request!(version)
        assert request.target_version == version
        assert request.state == :pending
        Security.cancel_upgrade_request!(request, actor: user(:admin))
      end
    end

    test "anything else is refused, and nothing is stored" do
      admin = user(:admin)

      for version <- [
            "1.18",
            "1.18.2.1",
            "v1.18.2",
            "1.18.2-rc.1",
            "1.18.2+build",
            "01.18.2",
            "1.18.x",
            "latest",
            "1.18.2@sha256:abc",
            "ghcr.io/the-verscienta/kiln_cms:1.18.2",
            "https://example.com/1.18.2",
            "1.18.2\n1.18.3",
            String.duplicate("1", 40) <> ".0.0",
            ""
          ] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Security.request_upgrade(%{target_version: version}, actor: admin),
               "accepted #{inspect(version)}"
      end

      assert {:error, %Ash.Error.Invalid{}} = Security.request_upgrade(%{}, actor: admin)
      assert Security.open_upgrade_request!(actor: admin) == nil
    end

    test "a request takes a version and nothing else" do
      for extra <- [
            %{image: "ghcr.io/x/y"},
            %{digest: "sha256:abc"},
            %{state: :claimed},
            %{expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)},
            %{claimed_by_credential_id: Ash.UUID.generate()}
          ] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Security.request_upgrade(Map.put(extra, :target_version, "1.18.2"),
                   actor: user(:admin)
                 )
      end
    end
  end

  describe "the pending time" do
    test "is an hour by default" do
      assert UpgradeRequest.pending_ttl_s() == 3600
      assert_in_delta seconds_left(request!()), 3600, 5
    end

    test "follows the setting, read when the request is made" do
      restore_pending_ttl()
      Application.put_env(:kiln_cms, :upgrade_request_pending_ttl_s, 7200)

      assert_in_delta seconds_left(request!()), 7200, 5
    end

    test "a setting that is no number of seconds is the default" do
      restore_pending_ttl()

      for bad <- ["3600", nil, 3600.0, :hour] do
        Application.put_env(:kiln_cms, :upgrade_request_pending_ttl_s, bad)
        assert UpgradeRequest.pending_ttl_s() == 3600
      end
    end

    test "is held between a minute and 24 hours" do
      restore_pending_ttl()

      for {set, read} <- [
            {0, 60},
            {-1, 60},
            {59, 60},
            {60, 60},
            {86_400, 86_400},
            {86_401, 86_400},
            {31_536_000, 86_400}
          ] do
        Application.put_env(:kiln_cms, :upgrade_request_pending_ttl_s, set)
        assert UpgradeRequest.pending_ttl_s() == read, "#{set} was read as something else"
      end

      assert_in_delta seconds_left(request!()), 86_400, 5
    end
  end

  describe "one open at a time" do
    test "a second request is refused with a clean error, pending or claimed" do
      admin = user(:admin)
      first = request!("1.18.2", admin)

      assert refused(Security.request_upgrade(%{target_version: "1.18.3"}, actor: admin)) ==
               :already_open

      {:ok, _claimed} = claim(first, updater())

      assert refused(Security.request_upgrade(%{target_version: "1.18.3"}, actor: admin)) ==
               :already_open

      assert [only] = Security.list_upgrade_requests!(actor: admin, page: false)
      assert only.id == first.id
      assert length(events(:upgrade_requested)) == 1
    end

    test "the index is the backstop: a second row holding the slot cannot be stored" do
      first = request!()

      assert_raise Ash.Error.Invalid, ~r/already open/, fn ->
        Ash.Seed.seed!(UpgradeRequest, %{
          target_version: "1.18.3",
          state: :claimed,
          expires_at: first.expires_at
        })
      end
    end

    test "after a pending request's time ran out, the next one expires it and takes the slot" do
      admin = user(:admin)
      old = time_out!(request!("1.18.2", admin))

      new = Security.request_upgrade!(%{target_version: "1.18.3"}, actor: admin)

      assert new.state == :pending
      assert stored(old).state == "expired"
      assert Security.open_upgrade_request!(actor: admin).id == new.id

      assert [expired] = events(:upgrade_request_expired)
      assert expired.target_id == old.id
      assert expired.actor_id == nil
      assert expired.metadata == %{"target_version" => "1.18.2", "was" => "pending"}
    end

    test "the same after a claimed request's time ran out" do
      old = time_out!(claimed!(updater()))

      new = request!("1.18.3")

      assert new.state == :pending
      assert stored(old).state == "expired"
      assert [%{metadata: %{"was" => "claimed"}}] = events(:upgrade_request_expired)
    end

    test "an ended request holds nothing" do
      admin = user(:admin)
      Security.cancel_upgrade_request!(request!("1.18.2", admin), actor: admin)

      assert %UpgradeRequest{state: :pending} = request!("1.18.3", admin)
    end

    test "a request is refused when the slot cannot be read" do
      admin = user(:admin)

      Security.with_upgrades_actor(nil, fn ->
        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.request_upgrade(%{target_version: "1.18.2"}, actor: admin)
      end)

      assert Security.open_upgrade_request!(actor: admin) == nil
    end
  end

  describe "claim" do
    test "a pending request is claimed, under the claim id and the actor's credential" do
      updater = updater()
      request = request!()
      id = claim_id()

      assert {:ok, claimed} = claim(request, updater, id)

      assert claimed.state == :claimed
      assert claimed.claim_id == id
      assert claimed.claimed_by_credential_id == updater.credential_id
      assert %DateTime{} = claimed.claimed_at
      assert DateTime.diff(claimed.expires_at, claimed.claimed_at) == 2 * 3600
      assert UpgradeRequest.claimed_ttl_s() == 2 * 3600

      assert [event] = events(:upgrade_request_claimed)
      assert event.target_type == "upgrade_request"
      assert event.target_id == request.id
      assert event.actor_id == nil

      assert event.metadata == %{
               "target_version" => "1.18.2",
               "claim_id" => id,
               "credential_id" => updater.credential_id
             }
    end

    test "the credential is the actor's, never an input" do
      assert {:error, %Ash.Error.Invalid{}} =
               Security.claim_upgrade_request(
                 request!(),
                 %{claim_id: claim_id(), claimed_by_credential_id: Ash.UUID.generate()},
                 actor: updater()
               )
    end

    test "the same claim id again gets the same row, unchanged, and no second event" do
      updater = updater()
      request = request!()
      id = claim_id()
      {:ok, first} = claim(request, updater, id)
      before = stored(first)

      # From the row as first read, and from the claimed one.
      for from <- [request, first] do
        assert {:ok, again} = claim(from, updater, id)
        assert again.id == first.id
        assert again.state == :claimed
        assert again.claim_id == id
        assert again.claimed_at == first.claimed_at
        assert again.expires_at == first.expires_at
        assert again.updated_at == first.updated_at
      end

      assert stored(first) == before
      assert length(events(:upgrade_request_claimed)) == 1
    end

    test "the same claim id again from the same credential, written in upper case" do
      id = claim_id()
      credential_id = Ash.UUID.generate()
      {:ok, first} = claim(request!(), Updater.new(credential_id), id)

      shouting = Updater.new(String.upcase(credential_id))
      assert shouting.credential_id == credential_id

      assert {:ok, again} = claim(first, shouting, id)
      assert again.updated_at == first.updated_at
      assert length(events(:upgrade_request_claimed)) == 1
    end

    test "another claim id is refused, and the claim stands" do
      updater = updater()
      id = claim_id()
      {:ok, claimed} = claim(request!(), updater, id)

      assert refused(claim(claimed, updater, claim_id())) == :claimed_by_another
      assert stored(claimed).claim_id == id
    end

    test "the same claim id from another credential is refused" do
      id = claim_id()
      {:ok, claimed} = claim(request!(), updater(), id)

      assert refused(claim(claimed, updater(), id)) == :claimed_by_another
    end

    test "a request whose time ran out is refused, and the refusal writes nothing" do
      request = time_out!(request!())
      before = stored(request)

      assert refused(claim(request, updater())) == :not_open

      assert stored(request) == before
      assert before.state == "pending"
      assert events(:upgrade_request_claimed) == []
      assert events(:upgrade_request_expired) == []
    end

    test "a claimed request whose time ran out does not answer its own claim id" do
      updater = updater()
      id = claim_id()
      {:ok, claimed} = claim(request!(), updater, id)
      time_out!(claimed)

      assert refused(claim(claimed, updater, id)) == :not_open
    end

    test "a cancelled, expired or closed request is refused" do
      admin = user(:admin)
      updater = updater()

      cancelled = Security.cancel_upgrade_request!(request!("1.18.2", admin), actor: admin)
      assert refused(claim(cancelled, updater)) == :not_open

      expired = time_out!(request!("1.18.2", admin))
      :ok = UpgradeRequestSweepWorker.sweep()
      assert refused(claim(expired, updater)) == :not_open

      closed = request!("1.18.2", admin)

      Security.report_upgrade!(
        %{outcome: "refused", reason: "downgrade", trigger: :button, request_id: closed.id},
        actor: updater
      )

      assert refused(claim(closed, updater)) == :not_open
    end

    test "a claim id is a uuid or a token of that alphabet, 16 to 64 characters" do
      updater = updater()
      request = request!()

      for bad <- [
            "",
            "short",
            String.duplicate("a", 65),
            "has spaces in it 0123",
            "semi;colon-0123456789",
            "../../etc/passwd-0123"
          ] do
        assert {:error, %Ash.Error.Invalid{}} = claim(request, updater, bad),
               "accepted #{inspect(bad)}"
      end

      assert {:error, %Ash.Error.Invalid{}} =
               Security.claim_upgrade_request(request, %{}, actor: updater)

      assert stored(request).state == "pending"
      assert {:ok, _claimed} = claim(request, updater, "Zm9vYmFyYmF6cXV4_-0123")
    end
  end

  describe "cancel" do
    test "a platform admin cancels a pending request, and is on the event" do
      admin = user(:admin)
      request = request!("1.18.2", user(:admin))

      assert {:ok, cancelled} = Security.cancel_upgrade_request(request, actor: admin)
      assert cancelled.state == :cancelled
      assert cancelled.closed_at == nil
      assert Security.open_upgrade_request!(actor: admin) == nil

      assert [event] = events(:upgrade_request_cancelled)
      assert event.actor_id == admin.id
      assert event.target_id == request.id
      assert event.metadata == %{"target_version" => "1.18.2"}
    end

    test "a claimed request cannot be cancelled" do
      admin = user(:admin)
      claimed = claimed!(updater())

      assert refused(Security.cancel_upgrade_request(claimed, actor: admin)) == :claimed
      assert stored(claimed).state == "claimed"
      assert events(:upgrade_request_cancelled) == []
    end

    test "a request claimed since the page read it cannot be cancelled either" do
      admin = user(:admin)
      as_read = request!("1.18.2", admin)
      {:ok, _claimed} = claim(as_read, updater())

      assert refused(Security.cancel_upgrade_request(as_read, actor: admin)) == :claimed
    end

    test "a request that already ended, or ran out of time, is refused" do
      admin = user(:admin)

      cancelled = Security.cancel_upgrade_request!(request!("1.18.2", admin), actor: admin)
      assert refused(Security.cancel_upgrade_request(cancelled, actor: admin)) == :not_open

      timed_out = time_out!(request!("1.18.2", admin))
      assert refused(Security.cancel_upgrade_request(timed_out, actor: admin)) == :not_open
      assert stored(timed_out).state == "pending"
    end
  end

  describe "the open request" do
    test "is the pending or claimed one, for the admin and for the updater" do
      admin = user(:admin)
      updater = updater()
      assert Security.open_upgrade_request!(actor: admin) == nil
      assert Security.open_upgrade_request!(actor: updater) == nil

      request = request!("1.18.2", admin)
      assert Security.open_upgrade_request!(actor: admin).id == request.id
      assert %UpgradeRequest{state: :pending} = Security.open_upgrade_request!(actor: updater)

      {:ok, _claimed} = claim(request, updater)
      assert %UpgradeRequest{state: :claimed} = Security.open_upgrade_request!(actor: updater)
    end

    test "a request whose time ran out is not returned, and the read writes nothing" do
      admin = user(:admin)
      updater = updater()
      request = time_out!(request!("1.18.2", admin))
      before = stored(request)
      events_before = event_counts()

      assert Security.open_upgrade_request!(actor: admin) == nil
      assert Security.open_upgrade_request!(actor: updater) == nil
      assert [_still_listed] = Security.list_upgrade_requests!(actor: admin, page: false)

      assert stored(request) == before
      assert before.state == "pending"
      assert event_counts() == events_before
    end

    test "no read records an event" do
      admin = user(:admin)
      updater = updater()
      request = request!("1.18.2", admin)
      events_before = event_counts()
      assert events_before == %{upgrade_requested: 1}

      Security.open_upgrade_request!(actor: admin)
      Security.open_upgrade_request!(actor: updater)
      Security.list_upgrade_requests!(actor: admin)
      Security.get_upgrade_request!(request.id, actor: admin)

      assert event_counts() == events_before
    end
  end

  describe "the request event" do
    test "names who asked and for which version, and the row names no one" do
      admin = user(:admin)
      request = request!("1.18.2", admin)

      assert [event] = events(:upgrade_requested)
      assert event.actor_id == admin.id
      assert event.actor_label == to_string(admin.email)
      assert event.target_type == "upgrade_request"
      assert event.target_id == request.id
      assert event.metadata == %{"target_version" => "1.18.2"}

      refute Enum.any?(Ash.Resource.Info.attributes(UpgradeRequest), &(&1.name == :user_id))
      assert Ash.Resource.Info.relationships(UpgradeRequest) == []
    end
  end

  describe "the sweep" do
    test "expires the request whose time ran out, and records it" do
      request = time_out!(request!())

      assert :ok = perform_job(UpgradeRequestSweepWorker, %{})

      assert stored(request).state == "expired"
      assert [event] = events(:upgrade_request_expired)
      assert event.target_id == request.id
      assert event.metadata == %{"target_version" => "1.18.2", "was" => "pending"}

      # Nothing left to do.
      assert :ok = UpgradeRequestSweepWorker.sweep()
      assert length(events(:upgrade_request_expired)) == 1
    end

    test "expires a stuck claim" do
      claimed = time_out!(claimed!(updater()))

      assert :ok = UpgradeRequestSweepWorker.sweep()

      assert stored(claimed).state == "expired"
      assert [%{metadata: %{"was" => "claimed"}}] = events(:upgrade_request_expired)
    end

    test "leaves an open request, and an ended one, alone" do
      admin = user(:admin)
      cancelled = Security.cancel_upgrade_request!(request!("1.18.2", admin), actor: admin)
      time_out!(cancelled)
      open = request!("1.18.3", admin)

      assert :ok = UpgradeRequestSweepWorker.sweep()

      assert stored(cancelled).state == "cancelled"
      assert stored(open).state == "pending"
      assert events(:upgrade_request_expired) == []
    end

    test "sweeps nothing when the requests cannot be read" do
      request = time_out!(request!())

      Security.with_upgrades_actor(nil, fn ->
        assert {:error, {:read_requests, Ash.Error.Forbidden}} = UpgradeRequestSweepWorker.sweep()
      end)

      assert stored(request).state == "pending"
    end

    test "expire refuses a request that is still open" do
      request = request!()

      assert refused(Security.expire_upgrade_request(request, actor: Security.upgrades_system())) ==
               :not_open

      assert stored(request).state == "pending"
    end
  end

  describe "a state this release doesn't know" do
    test "loads, is open in no sense, moves nowhere, and holds no slot" do
      admin = user(:admin)
      updater = updater()

      request =
        from_newer_release!(request!("1.18.2", admin), "upgrade_requests", "state", "paused")

      assert [%UpgradeRequest{state: %UnknownAtom{value: "paused"}} = loaded] =
               Security.list_upgrade_requests!(actor: admin, page: false)

      assert Security.open_upgrade_request!(actor: updater) == nil
      assert refused(claim(loaded, updater)) == :not_open
      assert refused(Security.cancel_upgrade_request(loaded, actor: admin)) == :not_open

      time_out!(request)
      assert :ok = UpgradeRequestSweepWorker.sweep()
      assert stored(request).state == "paused"

      assert %UpgradeRequest{state: :pending} = request!("1.18.3", admin)
    end
  end

  describe "who may do what" do
    test "a platform admin asks, cancels and reads, and may not claim" do
      admin = user(:admin)

      assert Security.can_request_upgrade?(admin, %{target_version: "1.18.2"})
      request = request!("1.18.2", admin)

      assert Security.can_cancel_upgrade_request?(admin, request)
      refute Security.can_claim_upgrade_request?(admin, request, %{claim_id: claim_id()})

      assert {:ok, [_one]} =
               Security.list_upgrade_requests(actor: admin, authorize_with: :error, page: false)

      assert {:ok, %UpgradeRequest{}} =
               Security.get_upgrade_request(request.id, actor: admin, authorize_with: :error)

      assert {:ok, %UpgradeRequest{}} =
               Security.open_upgrade_request(actor: admin, authorize_with: :error)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.claim_upgrade_request(request, %{claim_id: claim_id()}, actor: admin)
    end

    test "the updater reads the open request and claims it, and nothing else" do
      updater = updater()
      request = request!()

      assert {:ok, %UpgradeRequest{}} =
               Security.open_upgrade_request(actor: updater, authorize_with: :error)

      assert Security.can_claim_upgrade_request?(updater, request, %{claim_id: claim_id()})

      refute Security.can_request_upgrade?(updater, %{target_version: "1.18.3"})
      refute Security.can_cancel_upgrade_request?(updater, request)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.request_upgrade(%{target_version: "1.18.3"}, actor: updater)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.cancel_upgrade_request(request, actor: updater)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.list_upgrade_requests(actor: updater, authorize_with: :error)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.get_upgrade_request(request.id, actor: updater, authorize_with: :error)

      for call <- system_calls(request) do
        assert {:error, %Ash.Error.Forbidden{}} = call.(updater)
      end

      # Without `authorize_with: :error` a refused read is an empty answer.
      assert Security.list_upgrade_requests!(actor: updater, page: false) == []
    end

    test "everyone else gets nothing: a site's admin, an editor, a viewer, an API key, no actor" do
      request = request!()

      for {who, actor} <- others() do
        refute Security.can_request_upgrade?(actor, %{target_version: "1.18.3"}), "#{who}"
        refute Security.can_cancel_upgrade_request?(actor, request), "#{who}"

        refute Security.can_claim_upgrade_request?(actor, request, %{claim_id: claim_id()}),
               "#{who}"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.request_upgrade(%{target_version: "1.18.3"}, actor: actor),
               "#{who} asked"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.cancel_upgrade_request(request, actor: actor),
               "#{who} cancelled"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.claim_upgrade_request(request, %{claim_id: claim_id()}, actor: actor),
               "#{who} claimed"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.open_upgrade_request(actor: actor, authorize_with: :error),
               "#{who} read the open request"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.list_upgrade_requests(actor: actor, authorize_with: :error),
               "#{who} listed"

        assert Security.open_upgrade_request!(actor: actor) == nil, "#{who}"
        assert Security.list_upgrade_requests!(actor: actor, page: false) == [], "#{who}"
      end

      assert stored(request).state == "pending"
    end

    test "expiring, closing and their reads are the :upgrades system actor's alone" do
      request = request!()
      people = [user(:admin), updater() | Keyword.values(others())]

      for actor <- people, call <- system_calls(request) do
        assert {:error, %Ash.Error.Forbidden{}} = call.(actor)
      end

      system = Security.upgrades_system()

      assert {:ok, [_holder]} =
               Security.list_upgrade_requests_holding_slot(actor: system, authorize_with: :error)

      assert {:ok, %UpgradeRequest{}} =
               Security.get_upgrade_request_for_update(request.id,
                 actor: system,
                 authorize_with: :error
               )

      assert {:ok, []} =
               Security.list_timed_out_upgrade_requests(actor: system, authorize_with: :error)

      # And the system actor is no person: it neither asks, cancels nor claims.
      assert {:error, %Ash.Error.Forbidden{}} =
               Security.request_upgrade(%{target_version: "1.18.3"}, actor: system)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.cancel_upgrade_request(request, actor: system)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.open_upgrade_request(actor: system, authorize_with: :error)
    end
  end

  # The calls only the `:upgrades` system actor may make.
  defp system_calls(request) do
    [
      fn actor ->
        Security.list_upgrade_requests_holding_slot(actor: actor, authorize_with: :error)
      end,
      fn actor ->
        Security.get_upgrade_request_for_update(request.id, actor: actor, authorize_with: :error)
      end,
      fn actor ->
        Security.list_timed_out_upgrade_requests(actor: actor, authorize_with: :error)
      end,
      fn actor -> Security.expire_upgrade_request(request, actor: actor) end,
      fn actor ->
        Security.close_upgrade_request(
          request,
          %{credential_id: Ash.UUID.generate(), outcome: "upgraded"},
          actor: actor
        )
      end
    ]
  end

  describe "close, on its own" do
    # `:close` is run by a terminal report, which looks first. Its own guard
    # must hold without that look.
    defp close(request, credential_id) do
      Security.close_upgrade_request(
        request,
        %{credential_id: credential_id, outcome: "upgraded"},
        actor: Security.upgrades_system()
      )
    end

    test "a request claimed by another credential is refused" do
      request = claimed!(updater())
      before = stored(request)

      assert refused(close(request, Ash.UUID.generate())) == :claimed_by_another

      assert stored(request) == before
      assert events(:upgrade_request_closed) == []
    end

    test "a cancelled, an expired and a timed-out request are refused" do
      admin = user(:admin)
      updater = updater()

      cancelled = Security.cancel_upgrade_request!(request!("1.18.2", admin), actor: admin)

      expired =
        request!()
        |> time_out!()
        |> Security.expire_upgrade_request!(actor: Security.upgrades_system())

      timed_out_claimed = time_out!(claimed!(updater))

      for {what, request} <- [
            cancelled: cancelled,
            expired: expired,
            timed_out: timed_out_claimed
          ] do
        before = stored(request)

        assert refused(close(request, updater.credential_id)) == :not_open,
               "a #{what} request was closed"

        assert stored(request) == before
      end

      timed_out_pending = time_out!(request!())
      before = stored(timed_out_pending)
      assert refused(close(timed_out_pending, updater.credential_id)) == :not_open
      assert stored(timed_out_pending) == before

      assert events(:upgrade_request_closed) == []
    end

    test "the credential that claimed it closes it" do
      updater = updater()
      request = claimed!(updater)

      assert {:ok, %UpgradeRequest{state: :closed}} = close(request, updater.credential_id)
      assert [%{metadata: %{"was" => "claimed"}}] = events(:upgrade_request_closed)
    end
  end

  describe "the event and the change commit together, or neither does" do
    # `Security.with_actor(nil, ...)` takes the log's writer away, so the
    # event cannot be written.
    test "a request whose event cannot be written is not stored" do
      admin = user(:admin)

      assert {:error, _error} =
               Security.with_actor(nil, fn ->
                 Security.request_upgrade(%{target_version: "1.18.2"}, actor: admin)
               end)

      assert stored_count() == 0
      assert events(:upgrade_requested) == []

      # The slot was not taken.
      assert %UpgradeRequest{} = request!("1.18.2", admin)
    end

    test "a claim whose event cannot be written does not claim" do
      updater = updater()
      request = request!()
      before = stored(request)

      assert {:error, _error} = Security.with_actor(nil, fn -> claim(request, updater) end)

      assert stored(request) == before
      assert events(:upgrade_request_claimed) == []
      assert {:ok, %UpgradeRequest{state: :claimed}} = claim(request, updater)
    end
  end

  describe "the list" do
    test "is newest first, and its second page follows the first" do
      admin = user(:admin)

      for _n <- 1..5 do
        Security.cancel_upgrade_request!(request!("1.18.2", admin), actor: admin)
      end

      assert {:ok, first} = Security.list_upgrade_requests(actor: admin, page: [limit: 2])
      assert length(first.results) == 2
      assert first.more?

      assert {:ok, second} =
               Security.list_upgrade_requests(
                 actor: admin,
                 page: [limit: 2, after: List.last(first.results).__metadata__.keyset]
               )

      all = Security.list_upgrade_requests!(actor: admin, page: false)
      assert length(all) == 5

      assert Enum.map(first.results ++ second.results, & &1.id) ==
               all |> Enum.take(4) |> Enum.map(& &1.id)

      for [newer, older] <- Enum.chunk_every(all, 2, 1, :discard) do
        refute DateTime.before?(newer.inserted_at, older.inserted_at)
      end
    end
  end

  describe "a platform admin's API key" do
    # Asking for an upgrade, withdrawing one and reading them are a signed-in
    # person's. A key acts as its owner, so without the forbid a platform
    # admin's key would be a platform admin here.
    for access <- [:read, :draft_write, :read_write] do
      test "with #{access} access is refused request, cancel and every read" do
        admin = user(:admin)
        key = with_api_key(admin, unquote(access))

        refute Security.can_request_upgrade?(key, %{target_version: "1.18.2"})

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.request_upgrade(%{target_version: "1.18.2"}, actor: key)

        assert stored_count() == 0

        request = request!("1.18.2", admin)

        refute Security.can_cancel_upgrade_request?(key, request)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.cancel_upgrade_request(request, actor: key)

        assert stored(request).state == "pending"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.list_upgrade_requests(actor: key, authorize_with: :error, page: false)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.get_upgrade_request(request.id, actor: key, authorize_with: :error)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.open_upgrade_request(actor: key, authorize_with: :error)

        assert Security.list_upgrade_requests!(actor: key, page: false) == []
        assert Security.open_upgrade_request!(actor: key) == nil
      end
    end

    test "the same admin without a key still asks, reads and cancels; the updater still polls" do
      admin = user(:admin)
      request = request!("1.18.2", admin)

      assert {:ok, [_one]} =
               Security.list_upgrade_requests(actor: admin, authorize_with: :error, page: false)

      assert {:ok, %UpgradeRequest{}} =
               Security.open_upgrade_request(actor: admin, authorize_with: :error)

      assert {:ok, %UpgradeRequest{}} =
               Security.open_upgrade_request(actor: updater(), authorize_with: :error)

      assert {:ok, %UpgradeRequest{state: :cancelled}} =
               Security.cancel_upgrade_request(request, actor: admin)
    end
  end

  defp stored_count,
    do: KilnCMS.Repo.query!("SELECT count(*) FROM upgrade_requests").rows |> hd() |> hd()

  describe "under a shared console origin" do
    setup do
      KilnCMS.OrgFixtures.org("upgrade-second")
      :ok
    end

    test "a platform admin may not ask for an upgrade, and may still cancel one" do
      admin = user(:admin)

      request =
        KilnCMS.ConsoleOriginHelpers.declare_console_host()
        |> then(fn :ok -> request!("1.18.2", admin) end)

      KilnCMS.ConsoleOriginHelpers.forget_console_host()

      refute Security.can_request_upgrade?(admin, %{target_version: "1.18.3"})

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.request_upgrade(%{target_version: "1.18.3"}, actor: admin)

      assert {:ok, %UpgradeRequest{state: :cancelled}} =
               Security.cancel_upgrade_request(request, actor: admin)
    end
  end
end
