defmodule KilnCMS.Provenance.RotateSigningKeyTest do
  @moduledoc """
  Replacing the generated ML-DSA-65 key and deleting a retired one nothing opens
  (#3829): from which states, who may, what is left of the old key, and what
  still verifies. Two at once are in `RotateSigningKeyRaceTest`.
  """
  # async: false: the provenance config, SECRET_KEY_BASE and the log latch are
  # VM-global.
  use KilnCMS.DataCase, async: false
  @moduletag :capture_log

  import KilnCMS.Test.ProvenanceKeys

  import KilnCMS.Test.Upgrades,
    only: [user: 1, org_admin: 0, with_api_key: 2, events: 1]

  alias KilnCMS.CMS.Page
  alias KilnCMS.Firing
  alias KilnCMS.Keys.Reencrypt
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.GenerateMlDsaKeyWorker
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.SigningKey
  alias KilnCMS.Provenance.StoredKeys
  alias KilnCMS.Repo
  alias KilnCMS.SystemActor
  alias KilnCMS.Test.QueryCounting
  alias KilnCMS.Test.SecretKeyBaseRotation

  @body %{"title" => "Trusted"}

  setup do
    configure!()
    ml_dsa_supported!(true)
    :ok
  end

  defp ml_dsa_key do
    {:ok, key} = Signing.generate(:mldsa65)
    key
  end

  defp row(id), do: Repo.get!(SigningKey, id)
  defp rows, do: Repo.all(from k in SigningKey, order_by: k.id)
  defp published, do: Enum.map(KeyRegistry.additional(), &{&1.key_id, &1.status})

  defp rotate(row_id, actor \\ user(:admin)), do: MlDsaKey.rotate(row_id, actor: actor)

  defp refused(result) do
    assert {:error, %SigningKeyRefused{reason: reason} = error} = result
    assert MlDsaKey.describe(error) == Exception.message(error)
    reason
  end

  defp manifest do
    artifact = %{
      surface: :json,
      body: @body,
      fired_at: DateTime.utc_now(),
      source_version_id: nil
    }

    {:ok, manifest} =
      Provenance.manifest_for(artifact, %Page{slug: "trusted", custom_fields: %{}})

    manifest |> Jason.encode!() |> Jason.decode!()
  end

  defp ml_dsa_id(%{"signed_with" => [_rsa, %{"key_id" => id}]}), do: id

  defp verdicts(manifest) do
    for both? <- [false, true] do
      require_both!(both?)
      {verdict, _detail} = Provenance.verdict(%{manifest: manifest, body: @body})
      require_both!(false)
      verdict
    end
  end

  # What a stored key can be in the way of. `:ok` or not is its public half.
  defp store_in_state!(:sound), do: {store_pair!(ml_dsa_key()), :ok}
  defp store_in_state!(:no_private), do: {store!(public_only()), :ok}

  defp store_in_state!(:private_unopened),
    do: {store!(public_only(), %{private_key_encrypted: "whatever"}), :ok}

  defp store_in_state!(:unopened),
    do: {store!(public_only(), %{sealed_public_key: "whatever"}), :undecryptable}

  defp store_in_state!(:swapped),
    do: {store!(public_only(), %{key_id: key_id(public_only())}), :mismatch}

  defp store_in_state!(:revoked) do
    row = store_pair!(ml_dsa_key())
    configure_keys!(revoked_key_ids: [row.key_id])
    {row, :ok}
  end

  @status %{
    sound: :available,
    no_private: :rejected,
    private_unopened: :undecryptable,
    unopened: :undecryptable,
    swapped: :rejected
  }

  describe "rotating" do
    @describetag :ml_dsa

    test "retires the old key without its private half, and the new one signs" do
      old = store_pair!(ml_dsa_key())
      admin = user(:admin)

      assert {:ok, %SigningKey{} = new} = rotate(old.id, admin)
      assert new.status == :active
      refute new.key_id == old.key_id
      assert {:ok, %{key_id: id}} = MlDsaKey.fetch()
      assert id == new.key_id
      assert published() == [{new.key_id, :active}, {old.key_id, :retired}]

      retired = row(old.id)
      assert retired.status == :retired
      assert retired.private_key_encrypted == nil
      assert DateTime.diff(DateTime.utc_now(), retired.retired_at) in 0..60
      assert DateTime.compare(retired.updated_at, old.updated_at) == :gt

      for field <- [:alg, :key_id, :public_key_pem, :sealed_public_key, :inserted_at],
          do: assert(Map.fetch!(retired, field) == Map.fetch!(old, field))

      assert [event] = events(:provenance_key_rotated)
      assert event.actor_id == admin.id
      assert {event.target_type, event.target_id} == {"provenance_signing_key", new.id}
      assert event.metadata == %{"old_key_id" => old.key_id, "new_key_id" => new.key_id}
    end

    for state <- [:sound, :no_private, :private_unopened, :unopened, :swapped, :revoked] do
      test "from #{state}: a key that signs, and the old one worth what it was" do
        {old, public_half} = store_in_state!(unquote(state))
        revoked? = unquote(state) == :revoked

        expected = if revoked?, do: {:revoked, old.key_id}, else: @status[unquote(state)]
        assert MlDsaKey.status() == expected

        assert %{source: :stored, public_half: ^public_half, rotation_refusal: nil} =
                 MlDsaKey.state()

        verified_before? = published() != []
        assert {:ok, new} = rotate(old.id)
        assert MlDsaKey.status() == :available

        still = if verified_before?, do: [{old.key_id, :retired}], else: []
        assert published() == [{new.key_id, :active} | still]
        assert verified_before? == unquote(state) in [:sound, :no_private, :private_unopened]
        assert row(old.id).private_key_encrypted == nil
        # Never sealed again: that would make a planted row a trusted one.
        assert row(old.id).sealed_public_key == old.sealed_public_key
      end
    end

    # The event is written whatever a planted row calls itself, or nothing would
    # ever replace it.
    test "from a row whose key id was altered, which the event names as far as it can" do
      for {altered, logged} <- [
            {" padded \n", "padded"},
            {"", nil},
            {"  ", nil},
            {String.duplicate("x", 2_000), String.duplicate("x", 200)},
            {"'; \e[2J\"", "'; \e[2J\""}
          ] do
        old = store!(public_only())
        # As it is in the database, which casting would tidy.
        Repo.update_all(from(k in SigningKey, where: k.id == ^old.id), set: [key_id: altered])
        assert %{row_id: id, public_half: :mismatch, rotation_refusal: nil} = MlDsaKey.state()
        assert id == old.id
        assert {:ok, new} = rotate(id)
        assert row(old.id).status == :retired
        assert MlDsaKey.status() == :available

        assert event = Enum.find(events(:provenance_key_rotated), &(&1.target_id == new.id))
        assert event.metadata["old_key_id"] == logged
        assert event.metadata["new_key_id"] == new.key_id

        Repo.delete_all(SigningKey)
      end
    end

    test "what was signed before still verifies, one signature required or two" do
      old = store_pair!(ml_dsa_key())
      before = manifest()
      assert ml_dsa_id(before) == old.key_id
      assert verdicts(before) == [:verified, :verified]

      {:ok, second} = rotate(old.id)
      between = manifest()
      assert ml_dsa_id(between) == second.key_id
      {:ok, third} = rotate(second.id)
      assert ml_dsa_id(manifest()) == third.key_id

      for manifest <- [before, between, manifest()],
          do: assert(verdicts(manifest) == [:verified, :verified])

      assert published() |> Enum.map(&elem(&1, 1)) == [:active, :retired, :retired]
      assert Enum.count(rows(), & &1.private_key_encrypted) == 1

      # Revoked, the old one is worth nothing. Nothing else changes.
      configure_keys!(revoked_key_ids: [old.key_id])
      assert verdicts(before) == [:unverifiable, :unverifiable]
      assert verdicts(between) == [:verified, :verified]
    end

    test "takes hold inside a scope only for what resolves after it" do
      old = store_pair!(ml_dsa_key())

      KeyRegistry.with_cache(fn ->
        assert {:ok, %{key_id: id}} = MlDsaKey.fetch()
        assert id == old.key_id
        {:ok, new} = rotate(old.id)
        # One fire signs every surface alike.
        assert {:ok, %{key_id: ^id}} = MlDsaKey.fetch()
        # And a second rotation goes by the rows.
        assert MlDsaKey.state().key_id == new.key_id
        assert refused(rotate(old.id)) == :not_active
        assert {:ok, _third} = rotate(new.id)
      end)
    end

    test "leaves the background job nothing to do" do
      {:ok, new} = rotate(store_pair!(ml_dsa_key()).id)
      assert :ok = GenerateMlDsaKeyWorker.perform(%Oban.Job{})
      assert {:ok, %{key_id: id}} = MlDsaKey.fetch()
      assert id == new.key_id
      assert length(rows()) == 2
    end

    test "records the request it was asked in, and takes no key material" do
      old = store_pair!(ml_dsa_key())

      assert {:error, %Ash.Error.Invalid{}} =
               Firing.rotate_provenance_signing_key(old.id, %{public_key_pem: "x"},
                 actor: user(:admin)
               )

      assert {:ok, _new} =
               MlDsaKey.rotate(old.id,
                 actor: user(:admin),
                 context: %{security_request: %{ip: "192.0.2.7", user_agent: "test"}}
               )

      assert [%{ip: "192.0.2.7", user_agent: "test"}] = events(:provenance_key_rotated)
    end
  end

  describe "a rotation refused" do
    # Everything as it was: the rows, private halves and all, and the log.
    defp assert_refused(reason, row_id) do
      before = rows()
      assert MlDsaKey.rotation_refusal() == reason
      assert MlDsaKey.state().rotation_refusal == reason
      assert refused(rotate(row_id)) == reason
      assert rows() == before
      assert events(:provenance_key_rotated) == []
    end

    test "with provenance off" do
      %{id: id} = store!(public_only())
      configure_keys!(enabled: false)
      assert_refused(:disabled, id)
    end

    test "on a runtime that can't make a key" do
      %{id: id} = store!(public_only())
      ml_dsa_supported!(false)
      assert_refused(:unsupported, id)
    end

    test "with a key mounted that can't be used" do
      %{id: id} = store!(public_only())
      configure_keys!(ml_dsa_signing_key: {:file, %{"path" => "/nonexistent/ml-dsa.pem"}})
      assert_refused(:mounted, id)
      mount_ml_dsa!("not a key")
      assert_refused(:mounted, id)
    end

    @tag :ml_dsa
    test "with a key mounted, sound or revoked, or mounted inside a scope" do
      %{id: id} = store_pair!(ml_dsa_key())
      mounted = ml_dsa_key()

      KeyRegistry.with_cache(fn ->
        assert MlDsaKey.status() == :available
        mount_ml_dsa!(Signing.private_to_pem(mounted))
        assert_refused(:mounted, id)
      end)

      assert_refused(:mounted, id)
      configure_keys!(revoked_key_ids: [key_id(mounted)])
      assert_refused(:mounted, id)
    end

    test "with no active key to replace" do
      assert_refused(:missing, Ecto.UUID.generate())
      %{id: id} = store!(public_only(), %{status: :retired})
      assert_refused(:missing, id)
    end

    test "naming another key" do
      store!(public_only())
      retired = store!(public_only(), %{status: :retired})
      before = rows()

      for id <- [retired.id, Ecto.UUID.generate()],
          do: assert(refused(rotate(id)) == :not_active)

      assert {:error, %Ash.Error.Invalid{}} = rotate("nonsense")

      assert rows() == before
      assert events(:provenance_key_rotated) == []
    end

    @tag :ml_dsa
    test "the second time the same key is named" do
      old = store_pair!(ml_dsa_key())
      {:ok, _new} = rotate(old.id)
      before = rows()
      assert refused(rotate(old.id)) == :not_active
      assert rows() == before
      assert [_one] = events(:provenance_key_rotated)
    end

    test "when the keys can't be read" do
      %{id: id} = store!(public_only())
      lose_signing_keys_table!()
      assert MlDsaKey.rotation_refusal() == :unavailable
      assert refused(rotate(id)) == :unavailable
    end
  end

  describe "a rotation that fails part way" do
    @describetag :ml_dsa

    setup do
      %{old: store_pair!(ml_dsa_key())}
    end

    defp assert_old_key_signs(old) do
      assert rows() == [row(old.id)]
      assert row(old.id).private_key_encrypted == old.private_key_encrypted
      assert {:ok, %{key_id: id}} = MlDsaKey.fetch()
      assert id == old.key_id
    end

    test "because it can't be logged leaves the old key signing", %{old: old} do
      admin = user(:admin)

      Repo.query!(
        "ALTER TABLE instance_security_events ADD CHECK (type <> 'provenance_key_rotated')"
      )

      assert refused(rotate(old.id, admin)) == :unavailable
      assert_old_key_signs(old)
    end

    test "because the new row is refused doesn't repeat it in the log", %{old: old} do
      # What Postgres says of a failing row has the sealed private half in it.
      Repo.query!(
        "ALTER TABLE provenance_signing_keys ADD COLUMN extra integer NOT NULL DEFAULT 1"
      )

      Repo.query!("ALTER TABLE provenance_signing_keys ALTER COLUMN extra DROP DEFAULT")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert refused(rotate(old.id)) == :unavailable
        end)

      assert log =~ "changing a stored signing key failed"
      assert log =~ "not_null_violation"
      refute log =~ "Failing row"
      assert_old_key_signs(old)
    end

    test "because no key can be made leaves the old key signing", %{old: old} do
      admin = user(:admin)
      endpoint = Application.fetch_env!(:kiln_cms, KilnCMSWeb.Endpoint)
      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMSWeb.Endpoint, endpoint) end)

      # Nothing to seal the new one with.
      Application.put_env(
        :kiln_cms,
        KilnCMSWeb.Endpoint,
        Keyword.delete(endpoint, :secret_key_base)
      )

      assert_raise Ash.Error.Unknown, ~r/secret_key_base/, fn -> rotate(old.id, admin) end
      Application.put_env(:kiln_cms, KilnCMSWeb.Endpoint, endpoint)

      assert_old_key_signs(old)
      assert events(:provenance_key_rotated) == []
    end
  end

  describe "who may" do
    # `fun`'s result, and what it read of the keys and made. Traced from
    # outside: a process can't trace itself.
    defp watch(fun) do
      test = self()

      task =
        Task.async(fn ->
          receive do: (:go -> :ok)
          QueryCounting.queries(fun)
        end)

      :erlang.trace_pattern({Signing, :generate, 1}, true, [:global])
      :erlang.trace(task.pid, true, [:call, {:tracer, test}])
      send(task.pid, :go)
      {result, queries} = Task.await(task)
      :erlang.trace_delivered(:all)
      :erlang.trace_pattern({Signing, :generate, 1}, false, [:global])

      made? =
        receive do
          {:trace, _pid, :call, {Signing, :generate, _args}} -> true
        after
          100 -> false
        end

      key_queries = Enum.filter(queries, &(&1.sql =~ "provenance_signing_keys"))
      {result, key_queries, made?}
    end

    defp refused_actors do
      [
        editor: user(:editor),
        viewer: user(:viewer),
        site_admin: org_admin(),
        api_key: with_api_key(user(:admin), :read_write),
        nobody: nil,
        system: SystemActor.new(:security),
        lookalike: SystemActor.new(:release_second_factor_reset)
      ]
    end

    test "nobody else: Forbidden, with no key read and none made" do
      active = store!(public_only())
      gone = store!(public_only(), %{status: :retired, sealed_public_key: "whatever"})
      before = rows()

      for {who, actor} <- refused_actors() do
        # Whatever the state, which a refusal must not give away.
        for id <- [active.id, Ecto.UUID.generate()] do
          assert {{:error, %Ash.Error.Forbidden{}}, [], false} =
                   watch(fn -> rotate(id, actor) end),
                 "rotate as #{who}"
        end

        for row <- [active, gone] do
          assert {{:error, %Ash.Error.Forbidden{}}, [], false} =
                   watch(fn -> MlDsaKey.forget(row, actor: actor) end),
                 "forget as #{who}"
        end

        refute Firing.can_rotate_provenance_signing_key?(actor, active.id)
        refute Firing.can_forget_provenance_signing_key?(actor, gone)
      end

      assert rows() == before
      assert events(:provenance_key_rotated) == []
      assert events(:provenance_key_forgotten) == []
    end

    @tag :ml_dsa
    test "a platform admin, and the shell's actor, which may do nothing else" do
      gone = store!(public_only(), %{status: :retired, sealed_public_key: "whatever"})
      %{id: id} = store_pair!(ml_dsa_key())
      shell = MlDsaKey.shell()

      for actor <- [user(:admin), shell] do
        assert Firing.can_rotate_provenance_signing_key?(actor, id)
        assert Firing.can_forget_provenance_signing_key?(actor, gone)
      end

      assert {{:ok, _new}, [_ | _], true} = watch(fn -> rotate(id, shell) end)
      assert [%{actor_id: nil, metadata: %{"via" => "release"}}] = events(:provenance_key_rotated)

      assert {:ok, []} = Firing.list_provenance_signing_keys(actor: shell)
      refute Firing.can_generate_provenance_signing_key?(shell)
    end

    test "not a platform admin while the console shares an origin with sites" do
      %{id: id} = store!(public_only())
      gone = store!(public_only(), %{status: :retired, sealed_public_key: "whatever"})
      admin = user(:admin)
      assert Firing.can_rotate_provenance_signing_key?(admin, id)

      KilnCMS.OrgFixtures.org("rotate-second")
      assert {:error, %Ash.Error.Forbidden{}} = rotate(id, admin)
      assert {:error, %Ash.Error.Forbidden{}} = MlDsaKey.forget(gone, actor: admin)
      # The way that is left.
      assert Firing.can_rotate_provenance_signing_key?(MlDsaKey.shell(), id)
    end

    test "these are all the actions there are" do
      assert SigningKey |> Ash.Resource.Info.actions() |> Enum.map(& &1.name) |> Enum.sort() ==
               [:forget, :generate, :read, :rotate]
    end
  end

  describe "after SECRET_KEY_BASE was changed and the old one left out" do
    @describetag :ml_dsa

    setup do
      old = store_pair!(ml_dsa_key())
      before = manifest()
      lost = SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret(), previous: [])
      assert MlDsaKey.status() == :undecryptable
      assert verdicts(before) == [:unverifiable, :unverifiable]
      {:ok, new} = rotate(old.id)
      %{old: old, new: new, before: before, lost: lost}
    end

    defp unreadable(secrets) do
      for %{table: "provenance_signing_keys"} = report <-
            Reencrypt.run(old_secret_key_bases: secrets),
          into: %{},
          do: {report.column, report.unreadable}
    end

    defp said do
      {:error, message} = Reencrypt.run_and_report([], fn _line -> :ok end)
      message
    end

    test "a new key signs, and the old secret still brings the old one back", ctx do
      assert verdicts(manifest()) == [:verified, :verified]
      assert verdicts(ctx.before) == [:unverifiable, :unverifiable]

      # Its private half is erased, so only the public one is left to open.
      for wrong <- [[], [SecretKeyBaseRotation.new_secret()]] do
        assert unreadable(wrong) == %{
                 "private_key_encrypted" => [],
                 "sealed_public_key" => [ctx.old.id]
               }
      end

      assert said() =~ "forget_provenance_signing_key"

      assert unreadable([ctx.lost]) == %{
               "private_key_encrypted" => [],
               "sealed_public_key" => []
             }

      assert verdicts(ctx.before) == [:verified, :verified]
      # And now there is nothing to forget.
      assert refused(MlDsaKey.forget(row(ctx.old.id), actor: user(:admin))) == :opens
    end

    test "forgetting the old one leaves nothing unreadable", ctx do
      admin = user(:admin)
      assert MlDsaKey.forgettable?(row(ctx.old.id))
      assert :ok = MlDsaKey.forget(row(ctx.old.id), actor: admin)
      assert Enum.map(rows(), & &1.id) == [ctx.new.id]

      assert unreadable([]) == %{"private_key_encrypted" => [], "sealed_public_key" => []}
      assert Reencrypt.run_and_report([], fn _line -> :ok end) == :ok
      assert MlDsaKey.status() == :available

      assert [event] = events(:provenance_key_forgotten)
      assert event.actor_id == admin.id
      assert event.target_id == ctx.old.id
      assert event.metadata == %{"key_id" => ctx.old.key_id}
    end
  end

  describe "forgetting is refused" do
    defp assert_kept(reason, row) do
      before = rows()
      assert MlDsaKey.forgettable?(row) == false
      assert refused(MlDsaKey.forget(row, actor: user(:admin))) == reason
      assert rows() == before
      assert events(:provenance_key_forgotten) == []
    end

    test "for the active key, one that opens, and one that is only altered" do
      active = store!(public_only(), %{sealed_public_key: "whatever"})
      assert_kept(:active, active)

      sound = store!(public_only(), %{status: :retired})
      assert_kept(:opens, sound)

      {:ok, rsa} = Signing.generate(:rsa)

      for overrides <- [
            %{key_id: key_id(public_only())},
            %{public_key_pem: Signing.public_to_pem(public_only())},
            %{public_key_pem: Signing.public_to_pem(rsa.public)}
          ] do
        assert_kept(:mismatch, store!(public_only(), Map.put(overrides, :status, :retired)))
      end
    end

    test "for one only the previous secret opens" do
      row = store!(public_only(), %{status: :retired})
      SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret())
      assert_kept(:opens, row)
    end

    # What the page showed is not what is there now.
    test "by the row as it is, not as it was handed over" do
      row = store!(public_only(), %{status: :retired})
      stale = %{row | sealed_public_key: "whatever"}
      assert MlDsaKey.forgettable?(stale)
      assert refused(MlDsaKey.forget(stale, actor: user(:admin))) == :opens
      assert rows() == [row(row.id)]

      Repo.delete_all(SigningKey)
      assert {:error, %Ash.Error.Invalid{}} = MlDsaKey.forget(stale, actor: user(:admin))
    end

    test "when it can't be logged" do
      gone = store!(public_only(), %{status: :retired, sealed_public_key: "whatever"})
      admin = user(:admin)

      Repo.query!(
        "ALTER TABLE instance_security_events ADD CHECK (type <> 'provenance_key_forgotten')"
      )

      assert refused(MlDsaKey.forget(gone, actor: admin)) == :unavailable
      assert rows() == [row(gone.id)]
    end
  end

  describe "state/0" do
    defp assert_state(expected) do
      state = MlDsaKey.state()
      assert state == Map.merge(%{row_id: nil, revoked?: false, public_half: nil}, expected)
      # One answer, however it is asked.
      assert (state.problem || :available) == MlDsaKey.status()
      if state.problem, do: assert(is_binary(MlDsaKey.describe(state.problem)))
    end

    test "with no key" do
      none = %{source: :none, key_id: nil, problem: :missing, rotation_refusal: :missing}
      assert_state(none)
      store!(public_only(), %{status: :retired})
      assert_state(none)
    end

    for {name, problem, public_half} <- [
          {:no_private, :rejected, :ok},
          {:private_unopened, :undecryptable, :ok},
          {:unopened, :undecryptable, :undecryptable},
          {:swapped, :rejected, :mismatch}
        ] do
      test "with a stored key that can't sign (#{name})" do
        {row, _public_half} = store_in_state!(unquote(name))

        expected = %{
          source: :stored,
          row_id: row.id,
          key_id: row.key_id,
          problem: unquote(problem),
          public_half: unquote(public_half),
          rotation_refusal: nil
        }

        assert_state(expected)
        # Both are said, though only one is the problem.
        configure_keys!(revoked_key_ids: [row.key_id])
        assert_state(Map.put(expected, :revoked?, true))
      end
    end

    @tag :ml_dsa
    test "with a stored key that signs, then revoked" do
      %{id: row_id, key_id: id} = store_pair!(ml_dsa_key())

      expected = %{
        source: :stored,
        row_id: row_id,
        key_id: id,
        problem: nil,
        public_half: :ok,
        rotation_refusal: nil
      }

      assert_state(expected)
      configure_keys!(revoked_key_ids: [id])
      assert_state(%{expected | problem: {:revoked, id}} |> Map.put(:revoked?, true))
    end

    @tag :ml_dsa
    test "with a mounted key, whatever is stored" do
      store_pair!(ml_dsa_key())
      mounted = ml_dsa_key()
      mount_ml_dsa!(Signing.private_to_pem(mounted))
      id = key_id(mounted)
      expected = %{source: :mounted, key_id: id, problem: nil, rotation_refusal: :mounted}
      assert_state(expected)

      configure_keys!(revoked_key_ids: [id])
      assert_state(%{expected | problem: {:revoked, id}} |> Map.put(:revoked?, true))
    end

    test "with a mounted key that can't be used, or a runtime that can't use one" do
      row = store!(public_only())
      mount_ml_dsa!("not a key")

      expected = %{
        source: :mounted,
        key_id: nil,
        problem: {:unreadable, :not_an_ml_dsa_private_key},
        rotation_refusal: :mounted
      }

      assert_state(expected)
      ml_dsa_supported!(false)
      assert_state(%{expected | problem: :unsupported})
      configure_keys!(ml_dsa_signing_key: {:file, %{"path" => "/nonexistent/ml-dsa.pem"}})
      assert_state(%{expected | problem: :unsupported})

      configure_keys!(ml_dsa_signing_key: nil)

      assert_state(%{
        source: :stored,
        row_id: row.id,
        key_id: row.key_id,
        problem: :unsupported,
        public_half: :ok,
        rotation_refusal: :unsupported
      })
    end

    test "when the stored keys can't be read" do
      lose_signing_keys_table!()

      assert_state(%{
        source: :stored,
        key_id: nil,
        problem: :unavailable,
        rotation_refusal: :unavailable
      })
    end
  end

  describe "verifies/4" do
    defp verifies(row, rsa_status \\ :available) do
      public_half = with {:ok, _public} <- StoredKeys.check(row), do: :ok
      public_half = with {:error, reason} <- public_half, do: reason
      MlDsaKey.verifies(row.key_id, public_half, KeyRegistry.additional(), rsa_status)
    end

    test "goes by the row and by what is registered, and trusts no altered row" do
      sound = public_only()
      lost = public_only()
      unopened = %{status: :retired, sealed_public_key: "whatever"}
      good = store!(sound, %{status: :retired})
      gone = store!(lost, unopened)
      # Under the id of a key that is trusted, and no other row's.
      trusted = public_only()
      planted = store!(public_only(), %{status: :retired, key_id: key_id(trusted)})

      assert Enum.map([good, gone, planted], &verifies/1) == [:yes, :undecryptable, :mismatch]
      configure_keys!(retired_keys: Enum.map([lost, trusted], &Signing.public_to_pem/1))
      assert Enum.map([good, gone, planted], &verifies/1) == [:yes, :yes, :mismatch]

      configure_keys!(revoked_key_ids: [gone.key_id, planted.key_id])
      assert Enum.map([good, gone, planted], &verifies/1) == [:yes, :revoked, :revoked]

      assert MlDsaKey.verifies(good.key_id, :ok, [], :available) == :unavailable
      assert MlDsaKey.verifies(nil, nil, KeyRegistry.additional(), :available) == nil
      ml_dsa_supported!(false)
      assert verifies(good) == :unsupported
    end

    test "promises only the key's own signatures without a usable RSA key" do
      good = store!(public_only())
      gone = store!(public_only(), %{status: :retired, sealed_public_key: "whatever"})

      for status <- [:missing, :undecryptable] do
        assert verifies(good, status) == :signatures_only
        assert verifies(gone, status) == :undecryptable
      end

      # A valid ML-DSA-65 signature stands beside one by a revoked RSA key.
      assert verifies(good, {:revoked, key_id(public_only())}) == :yes
    end
  end

  describe "describe/1" do
    @rotate "rotate_provenance_signing_key"

    test "offers a rotation for a stored key, and never for a mounted one" do
      id = key_id(public_only())

      for problem <- [:undecryptable, :rejected, {:revoked, id}] do
        assert MlDsaKey.describe(problem) =~ @rotate
        assert MlDsaKey.describe(problem) =~ "KILN_PROVENANCE_ML_DSA_KEY_FILE"
      end

      mount_ml_dsa!("whatever it holds")

      for problem <- [{:revoked, id}, {:unreadable, :not_an_ml_dsa_private_key}, :unsupported],
          do: refute(MlDsaKey.describe(problem) =~ @rotate)

      assert MlDsaKey.describe({:revoked, id}) =~ "KILN_PROVENANCE_ML_DSA_KEY_FILE"
    end

    # Only a private half may be what doesn't open.
    test "says nothing of old content for a key that can't be decrypted" do
      refute MlDsaKey.describe(:undecryptable) =~ "fired again"
    end

    test "says every refusal" do
      for reason <- [
            :disabled,
            :mounted,
            :unsupported,
            :missing,
            :not_active,
            :active,
            :opens,
            :mismatch,
            :unavailable
          ] do
        message = MlDsaKey.describe(SigningKeyRefused.exception(reason: reason))
        refute message =~ "refused the change"
      end
    end
  end
end
