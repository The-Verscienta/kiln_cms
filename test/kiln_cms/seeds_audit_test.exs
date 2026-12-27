defmodule KilnCMS.SeedsAuditTest do
  @moduledoc """
  `priv/repo/seeds.exs` on an instance that already has an admin (#3320): the
  accounts it adds are granted their roles on the record and a new admin raises
  the platform alert. On a fresh database it stays silent, as `/setup` is, and
  an account that already exists is never promoted.

  The script is evaluated for real, its output captured.
  """
  # async: false: `System.put_env/2` and the alerts switch are VM-global.
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Bootstrap
  alias KilnCMS.Accounts.SeededAccount
  alias KilnCMS.Accounts.User
  alias KilnCMS.Test.SecurityAlerts

  @seeds Path.expand("../../priv/repo/seeds.exs", __DIR__)
  @env_vars ~w(ADMIN_EMAIL ADMIN_PASSWORD EDITOR_EMAIL EDITOR_PASSWORD)

  setup do
    previous = Map.new(@env_vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    Enum.each(@env_vars, &System.delete_env/1)

    n = System.unique_integer([:positive])
    emails = %{admin: "seed-admin-#{n}@example.com", editor: "seed-editor-#{n}@example.com"}
    System.put_env("ADMIN_EMAIL", emails.admin)
    System.put_env("EDITOR_EMAIL", emails.editor)

    SecurityAlerts.enable()
    emails
  end

  defp seed!, do: capture_io(fn -> Code.eval_file(@seeds) end)

  defp seeded_user(email), do: Accounts.get_user_by_email!(email, authorize?: false)

  defp account!(role, email \\ "seed-was-here-#{System.unique_integer([:positive])}@example.com") do
    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  # authorize?: false: the test reads the log back as nobody.
  defp role_events(user_id) do
    [tenant: Accounts.default_org_id(), authorize?: false]
    |> KilnCMS.Security.list_events!()
    |> Enum.filter(&(&1.type in [:role_granted, :role_revoked] and &1.target_id == user_id))
  end

  defp alerts, do: Enum.map(SecurityAlerts.dispatches(), &{&1["scope"], &1["kind"]})

  test "with an admin already there, both grants are recorded and the admin's raises one alert",
       %{admin: admin_email, editor: editor_email} do
    account!(:admin)

    assert seed!() =~ "created admin user: #{admin_email}"

    for {email, role} <- [{admin_email, :admin}, {editor_email, :editor}] do
      user = seeded_user(email)
      assert user.role == role
      assert %DateTime{} = user.confirmed_at

      assert [event] = role_events(user.id)
      assert event.type == :role_granted
      assert event.org_id == Accounts.default_org_id()
      assert event.actor_id == nil
      assert event.metadata["role"] == Atom.to_string(role)
      assert event.metadata["previous_role"] == "viewer"
      assert event.metadata["level"] == "platform"
    end

    assert alerts() == [{"platform", "new_admin"}]

    # A second run finds both and adds nothing.
    assert seed!() =~ "admin user already exists: #{admin_email}"
    assert [_one] = role_events(seeded_user(admin_email).id)
    assert [_one] = role_events(seeded_user(editor_email).id)
    assert alerts() == [{"platform", "new_admin"}]
  end

  test "on a fresh database neither account is recorded or alerted",
       %{admin: admin_email, editor: editor_email} do
    refute Bootstrap.bootstrapped?()

    seed!()

    # The editor comes after this run's own admin, and is still a first account.
    for {email, role} <- [{admin_email, :admin}, {editor_email, :editor}] do
      user = seeded_user(email)
      assert user.role == role
      assert role_events(user.id) == []
    end

    assert alerts() == []
  end

  test "an existing account is not promoted, and the rest of the script still runs",
       %{editor: editor_email} do
    account!(:admin)
    viewer_email = "seed-viewer-#{System.unique_integer([:positive])}@example.com"
    viewer = account!(:viewer, viewer_email)
    System.put_env("ADMIN_EMAIL", viewer_email)

    # No demo content yet, and nobody to write it as.
    output = seed!()

    assert output =~ "viewer user already exists: #{viewer_email}"
    assert output =~ "not made admin"
    assert output =~ "skipped page welcome: #{viewer_email} is not an admin"
    assert seeded_user(viewer_email).role == :viewer
    assert role_events(viewer.id) == []
    assert alerts() == []
    assert seeded_user(editor_email).role == :editor
  end

  test "with no admin at all, an existing account is pointed at /setup, not at Accounts" do
    refute Bootstrap.bootstrapped?()
    viewer_email = "seed-viewer-#{System.unique_integer([:positive])}@example.com"
    account!(:viewer, viewer_email)
    System.put_env("ADMIN_EMAIL", viewer_email)

    output = seed!()

    assert output =~ "there is no admin yet, so create one at /setup"
    refute output =~ "under Accounts"
    assert seeded_user(viewer_email).role == :viewer
    refute Bootstrap.bootstrapped?()
  end

  test "a nameless demo account at another role gets its name and the notice" do
    account!(:admin)
    account!(:viewer, "admin@kiln.test")
    System.delete_env("ADMIN_EMAIL")

    output = seed!()

    assert output =~ "left as it is, not made admin"
    assert output =~ "adding display name"
    assert %{role: :viewer, name: "Demo Admin"} = seeded_user("admin@kiln.test")
  end

  test "SeededAccount refuses a role among the attributes" do
    # Built at run time: the compiler already rejects the literal.
    attrs = Map.new([{:email, "x@example.com"}, {:role, :admin}])

    assert_raise FunctionClauseError, fn ->
      SeededAccount.create!(attrs, :admin)
    end
  end
end
