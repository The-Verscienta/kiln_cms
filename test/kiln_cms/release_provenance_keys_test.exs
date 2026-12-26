defmodule KilnCMS.ReleaseProvenanceKeysTest do
  @moduledoc """
  `KilnCMS.Release.rotate_provenance_signing_key/1` and
  `forget_provenance_signing_key/1` (#3829): the operator's way at a shell on the
  server. What the actions do is in `KilnCMS.Provenance.RotateSigningKeyTest`.
  """
  # async: false: the provenance config is VM-global.
  use KilnCMS.DataCase, async: false
  @moduletag :capture_log

  import ExUnit.CaptureIO
  import KilnCMS.Test.ProvenanceKeys
  import KilnCMS.Test.Upgrades, only: [events: 1, user: 1]

  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.SigningKey
  alias KilnCMS.Release
  alias KilnCMS.Repo

  setup do
    configure!()
    ml_dsa_supported!(true)
    :ok
  end

  defp run(fun) do
    {result, out} = with_io(fun)
    # Whatever went wrong is printed as well: `rpc` exits 0 either way.
    with {:error, message} <- result, do: assert(out =~ message)
    refute out =~ "BEGIN"
    {result, out}
  end

  defp rotate(key_id \\ nil, serving? \\ true),
    do: run(fn -> Release.run_rotate_provenance_signing_key(key_id, serving?) end)

  defp forget(key_id, serving? \\ true),
    do: run(fn -> Release.run_forget_provenance_signing_key(key_id, serving?) end)

  defp rows, do: Repo.all(from k in SigningKey, order_by: k.id)

  defp store_sound! do
    {:ok, key} = Signing.generate(:mldsa65)
    store_pair!(key)
  end

  defp store_forgettable!,
    do: store!(public_only(), %{status: :retired, sealed_public_key: "whatever"})

  test "both are refused under eval, and change nothing" do
    active = store!(public_only())
    retired = store_forgettable!()
    before = rows()

    for {result, out} <- [
          rotate(nil, false),
          rotate(active.key_id, false),
          forget(retired.key_id, false)
        ] do
      assert {:error, _message} = result
      assert out =~ "bin/kiln_cms rpc"
    end

    assert rows() == before
  end

  describe "with no argument" do
    defp assert_shown(expected_id, expected) do
      before = rows()
      {result, out} = rotate()
      assert result == {:ok, expected_id}
      assert out =~ "Nothing changed."
      for text <- expected, do: assert(out =~ text)
      assert rows() == before
      out
    end

    @unopened "can't be verified, because no configured SECRET_KEY_BASE opens the key"

    test "says there is no key" do
      assert_shown(nil, ["No stored", "It can't be rotated"])
    end

    @tag :ml_dsa
    test "names the key and gives the call" do
      %{key_id: id} = store_sound!()

      assert_shown(id, [
        "It signs manifests",
        ~s|rpc 'KilnCMS.Release.rotate_provenance_signing_key("#{id}")'|
      ])
    end

    test "says what is wrong with one, and what a rotation won't bring back" do
      %{key_id: id} = store!(public_only(), %{sealed_public_key: "whatever"})
      assert_shown(id, ["can't be decrypted", @unopened, ~s|("#{id}")|])
      Repo.delete_all(SigningKey)

      %{key_id: id} = store!(public_only())
      assert_shown(id, ["private half is missing", "What it signed can be verified."])
      configure_keys!(revoked_key_ids: [id])
      assert_shown(id, ["can't be verified, because the key is revoked"])
    end

    test "says old content is good when only the private half doesn't open, or the public one is registered" do
      for overrides <- [%{private_key_encrypted: "whatever"}, %{sealed_public_key: "whatever"}] do
        public = public_only()
        %{key_id: id} = store!(public, overrides)
        configure_keys!(retired_keys: [Signing.public_to_pem(public)])
        out = assert_shown(id, ["can't be decrypted", "What it signed can be verified."])
        refute out =~ "again"
        Repo.delete_all(SigningKey)
      end
    end

    @tag :ml_dsa
    test "doesn't say it signs with provenance off or without a usable RSA key" do
      %{key_id: id} = store_sound!()
      {:ok, %{key_id: rsa}} = Provenance.KeyRegistry.current()

      assert_unsigned = fn expected ->
        out = assert_shown(id, expected)
        refute out =~ "It signs manifests"
        out
      end

      configure_keys!(revoked_key_ids: [rsa])
      # A revoked RSA key is no bar to what the two signed together.
      assert_unsigned.(["the RSA key #{rsa} is revoked", "What it signed can be verified."])

      configure_keys!(revoked_key_ids: [], signing_key: {:env, %{"var" => "KILN_TEST_UNSET_R"}})
      out = assert_unsigned.(["there is no usable RSA key", "signatures it made can still be"])
      refute out =~ "What it signed can be verified"

      {:ok, :generated} = Provenance.ensure_key(user(:admin))
      Repo.query!("UPDATE provenance_settings SET private_key_encrypted = 'whatever'")
      Provenance.forget_stored_key()
      assert Provenance.key_status() == :undecryptable
      assert_unsigned.(["the RSA key can't be decrypted", "signatures it made can still be"])

      configure_keys!(enabled: false)
      assert_unsigned.(["Provenance is off"])
    end

    test "doesn't call keys that can't be read missing" do
      store!(public_only())
      lose_signing_keys_table!()
      assert {{:error, message}, out} = rotate()
      assert message =~ "could not be read"
      refute out =~ "No stored"
    end

    test "puts no altered id into a command to paste, but the row's, which works" do
      id = ~s|x")'; echo pwned; '\e[2J|
      %{id: row_id} = store!(public_only(), %{key_id: id})
      out = assert_shown(id, ["changed outside Kiln", inspect(id), ~s|("#{row_id}")|])
      refute out =~ id

      if Signing.can_sign?(:mldsa65) do
        assert {{:ok, _new}, out} = rotate(row_id)
        assert out =~ "changed outside Kiln"
        assert Repo.get!(SigningKey, row_id).status == :retired
      end
    end

    test "offers nothing for a mounted key" do
      %{key_id: id} = store!(public_only())
      mount_ml_dsa!("not a key")
      out = assert_shown(nil, ["is mounted", "It can't be rotated"])
      refute out =~ id
      refute out =~ "rotate_provenance_signing_key("
    end
  end

  describe "rotating" do
    @describetag :ml_dsa

    test "replaces the key named, as nobody, and logs it" do
      old = store_sound!()
      # As pasted from a terminal.
      {{:ok, new}, out} = rotate(" #{old.key_id}\n")

      assert %{key_id: ^new, problem: nil} = MlDsaKey.state()
      assert out =~ new
      assert out =~ "What the old one signed can be verified."
      assert out =~ "This doesn't revoke the old one"

      assert [event] = events(:provenance_key_rotated)
      assert {event.actor_id, event.actor_label} == {nil, nil}

      assert event.metadata == %{
               "old_key_id" => old.key_id,
               "new_key_id" => new,
               "via" => "release"
             }

      {{:error, message}, _out} = rotate(old.key_id)
      assert message =~ "may have been replaced already"
      assert length(rows()) == 2
    end

    test "says when the old key's content has to be fired again" do
      %{key_id: id} = store!(public_only(), %{sealed_public_key: "whatever"})
      {{:ok, new}, out} = rotate(id)
      assert out =~ "What the old one signed can't be verified"
      assert out =~ "fire that content again"

      configure_keys!(revoked_key_ids: [new])
      {{:ok, _newer}, out} = rotate(new)
      assert out =~ "can't be verified, because the key is revoked"
      refute out =~ "This doesn't revoke"
    end

    test "promises nothing for the content without a usable RSA key" do
      %{key_id: id} = store_sound!()
      configure_keys!(signing_key: {:env, %{"var" => "KILN_TEST_UNSET_R"}})
      {{:ok, _new}, out} = rotate(id)
      assert out =~ "The signatures the old one made can still be checked."
      refute out =~ "signed can be verified"
    end
  end

  test "a rotation refused says why" do
    %{key_id: id} = store!(public_only())
    configure_keys!(enabled: false)
    assert {{:error, message}, _out} = rotate(id)
    assert message =~ "provenance is off"
    assert {{:error, "Give the id" <> _rest}, _out} = rotate(:latest)
  end

  test "forgetting takes the key's id or its row's, which is what re-encrypting prints" do
    for field <- [:key_id, :id] do
      row = store_forgettable!()
      assert {{:ok, key_id}, _out} = forget(Map.fetch!(row, field))
      assert key_id == row.key_id
      assert rows() == []
    end

    assert [%{actor_id: nil, metadata: %{"via" => "release"}}, _first] =
             events(:provenance_key_forgotten)
  end

  test "forgetting anything else is refused" do
    active = store!(public_only(), %{sealed_public_key: "whatever"})
    retired = store!(public_only(), %{status: :retired})
    before = rows()

    for {id, expected} <- [
          {active.key_id, "Rotate it first"},
          {retired.id, "still opens"},
          {key_id(public_only()), "No stored provenance signing key"},
          {Ecto.UUID.generate(), "No stored provenance signing key"},
          {nil, "as a string"}
        ] do
      assert {{:error, message}, _out} = forget(id)
      assert message =~ expected
    end

    assert rows() == before
    assert events(:provenance_key_forgotten) == []
  end

  test "keys that can't be read are not reported as gone" do
    %{key_id: id} = store_forgettable!()
    lose_signing_keys_table!()
    assert {{:error, message}, _out} = forget(id)
    assert message =~ "could not be read"
  end
end
