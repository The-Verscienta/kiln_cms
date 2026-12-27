defmodule KilnCMS.Provenance.GenerateMlDsaKeyWorkerTest do
  @moduledoc """
  How an install gets its ML-DSA-65 key (#3829): the boot job, and
  `Provenance.ensure_key/1` for `/setup` and the overview's button.
  """
  # async: false: the provenance config and SECRET_KEY_BASE are VM-global.
  use KilnCMS.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import KilnCMS.Test.ProvenanceKeys

  alias KilnCMS.Accounts.Bootstrap
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.GenerateMlDsaKeyWorker
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.SigningKey
  alias KilnCMS.Repo

  setup do
    configure!()
    ml_dsa_supported!(true)
    :ok
  end

  defp perform(meta \\ %{}),
    do: GenerateMlDsaKeyWorker.perform(%Oban.Job{args: %{}, meta: meta})

  defp stored, do: Repo.aggregate(SigningKey, :count)

  defp jobs do
    Repo.all(from j in Oban.Job, where: j.worker == "KilnCMS.Provenance.GenerateMlDsaKeyWorker")
  end

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "mldsaw-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp first_admin do
    %{
      email: "first-#{System.unique_integer([:positive])}@example.com",
      password: "password123456",
      password_confirmation: "password123456"
    }
  end

  defp no_rsa_key!,
    do: configure_keys!(signing_key: {:env, %{"var" => "KILN_TEST_UNSET_RSA"}})

  describe "the job" do
    @tag :ml_dsa
    test "makes one key, beside a mounted RSA one, and only one" do
      assert :ok = perform()
      assert MlDsaKey.status() == :available
      {:ok, %{key_id: id}} = MlDsaKey.fetch()

      assert :ok = perform()
      assert {:ok, %{key_id: ^id}} = MlDsaKey.fetch()
      assert stored() == 1
    end

    test "makes none with provenance off" do
      configure_keys!(enabled: false)
      assert :ok = perform()
      assert stored() == 0
    end

    test "leaves itself for another node a while, on a runtime without ML-DSA-65" do
      ml_dsa_supported!(false)
      assert {:snooze, 30} = perform()
      assert :ok = perform(%{"snoozed" => 10})
      assert stored() == 0
    end

    test "waits a while for an RSA key, then gives up until the next boot" do
      no_rsa_key!()
      assert {:snooze, 30} = perform()
      assert {:snooze, 30} = perform(%{"snoozed" => 9})
      assert :ok = perform(%{"snoozed" => 10})
      assert stored() == 0
    end

    test "makes none beside a revoked RSA key" do
      {:ok, %{key_id: id}} = Provenance.KeyRegistry.current()
      configure_keys!(revoked_key_ids: [id])
      assert :ok = perform()
      assert stored() == 0
    end

    test "never replaces a mounted key that can't be used" do
      {:ok, rsa} = Signing.generate(:rsa)

      for source <- [
            {:file, %{"path" => "/nonexistent/ml-dsa.pem"}},
            {:file, %{"path" => mount_ml_dsa!(Signing.private_to_pem(rsa))}}
          ] do
        configure_keys!(ml_dsa_signing_key: source)
        log = capture_log(fn -> assert :ok = perform() end)
        assert log =~ "KILN_PROVENANCE_ML_DSA_KEY_FILE"
        refute log =~ "BEGIN"
        assert stored() == 0
      end
    end

    @tag :ml_dsa
    test "never replaces a revoked mounted key" do
      {:ok, key} = Signing.generate(:mldsa65)
      mount_ml_dsa!(Signing.private_to_pem(key))
      configure_keys!(revoked_key_ids: [key_id(key)])
      assert capture_log(fn -> assert :ok = perform() end) =~ key_id(key)
      assert stored() == 0
    end

    test "leaves a stored key that can't sign, and says what to do" do
      row = store!(public_only())
      log = capture_log(fn -> assert :ok = perform() end)
      assert log =~ "mount a new key with KILN_PROVENANCE_ML_DSA_KEY_FILE"
      assert [%{id: id}] = Repo.all(from k in SigningKey, select: %{id: k.id})
      assert id == row.id
    end

    test "is retried when the stored keys can't be read" do
      lose_signing_keys_table!()
      assert {:error, message} = perform()
      assert message =~ "could not be read"
    end
  end

  describe "enqueue/0" do
    test "queues one job, ten minutes out, and no second while it waits" do
      assert :ok = GenerateMlDsaKeyWorker.enqueue()
      assert :ok = GenerateMlDsaKeyWorker.enqueue()
      assert [%{state: "scheduled", max_attempts: 20} = job] = jobs()
      assert_in_delta DateTime.diff(job.scheduled_at, DateTime.utc_now()), 600, 30

      # A finished one doesn't stop the next boot.
      Repo.update_all(Oban.Job, set: [state: "completed", completed_at: DateTime.utc_now()])
      assert :ok = GenerateMlDsaKeyWorker.enqueue()
      assert length(jobs()) == 2
    end

    test "queues nothing with a key there, no ML-DSA-65, or provenance off" do
      store!(public_only())
      GenerateMlDsaKeyWorker.enqueue()
      Repo.delete_all(SigningKey)

      ml_dsa_supported!(false)
      GenerateMlDsaKeyWorker.enqueue()

      ml_dsa_supported!(true)
      configure_keys!(enabled: false)
      GenerateMlDsaKeyWorker.enqueue()
      assert jobs() == []
    end

    test "still queues when the stored keys can't be read: the job asks again" do
      lose_signing_keys_table!()
      assert :ok = GenerateMlDsaKeyWorker.enqueue()
      assert [_job] = jobs()
    end

    test "is off at boot here" do
      assert Application.get_env(:kiln_cms, :ml_dsa_key_generation_on_boot) == false
    end
  end

  describe "ensure_key/1" do
    @tag :ml_dsa
    test "makes both keys, once" do
      no_rsa_key!()
      admin = user(:admin)
      assert {:ok, :generated} = Provenance.ensure_key(admin)
      assert Provenance.key_status() == :available
      assert MlDsaKey.status() == :available
      assert {:ok, :exists} = Provenance.ensure_key(admin)
      assert stored() == 1
    end

    @tag :ml_dsa
    test "adds the second to an RSA key that is there" do
      assert {:ok, :exists} = Provenance.ensure_key(user(:admin))
      assert MlDsaKey.status() == :available
    end

    @tag :ml_dsa
    test "/setup makes both" do
      no_rsa_key!()
      assert {:ok, _admin, []} = Bootstrap.create_first_admin(first_admin())
      assert Provenance.key_status() == :available
      assert MlDsaKey.status() == :available
    end

    test "/setup survives failing to make the second, and logs it" do
      no_rsa_key!()
      lose_signing_keys_table!()

      log =
        capture_log(fn ->
          assert {:ok, _admin, []} = Bootstrap.create_first_admin(first_admin())
        end)

      assert Provenance.key_status() == :available
      assert log =~ "could not be read"
    end

    test "is not an elevation: the second is made as the actor, who may be refused" do
      log = capture_log(fn -> assert {:ok, :exists} = Provenance.ensure_key(user(:editor)) end)
      assert log =~ "Could not generate an ML-DSA-65 provenance signing key"
      assert stored() == 0
    end

    test "makes none, and logs nothing, without ML-DSA-65 or with provenance off" do
      admin = user(:admin)
      ml_dsa_supported!(false)
      assert capture_log(fn -> assert {:ok, :exists} = Provenance.ensure_key(admin) end) == ""
      ml_dsa_supported!(true)
      configure_keys!(enabled: false)
      assert capture_log(fn -> assert {:ok, :exists} = Provenance.ensure_key(admin) end) == ""
      assert stored() == 0
    end

    test "makes none beside a mounted key that can't be used" do
      configure_keys!(ml_dsa_signing_key: {:file, %{"path" => "/nonexistent/ml-dsa.pem"}})
      log = capture_log(fn -> assert {:ok, :exists} = Provenance.ensure_key(user(:admin)) end)
      assert log =~ "/nonexistent/ml-dsa.pem"
      assert stored() == 0
    end
  end
end
