defmodule KilnCMS.Staging.ScrubConsentGateTest do
  @moduledoc """
  The consent publish gate on a scrubbed clone (#2976). The scrub clears who
  granted a consent, not the consent: content cleared on production publishes
  on the clone, and content that never was is still refused.
  """
  # async: false: the gate's config is VM-global (as in consent_test.exs).
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Staging.Scrub

  setup do
    prev = Application.fetch_env(:kiln_cms, :consent)
    Application.put_env(:kiln_cms, :consent, required_before_publish: [:reviewer_signoff])

    on_exit(fn ->
      case prev do
        {:ok, config} -> Application.put_env(:kiln_cms, :consent, config)
        :error -> Application.delete_env(:kiln_cms, :consent)
      end
    end)
  end

  test "a cleared consent still satisfies the gate, and a missing one still refuses" do
    admin =
      Ash.Seed.seed!(Accounts.User, %{
        email: "scrub-gate-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    [cleared, uncleared] =
      for title <- ["Cleared", "Uncleared"] do
        slug = "scrub-gate-#{System.unique_integer([:positive])}"
        CMS.create_post!(%{title: title, slug: slug}, actor: admin)
      end

    CMS.record_consent!(
      %{
        content_type: "post",
        content_id: cleared.id,
        kind: :reviewer_signoff,
        grantor: "Dr. Ada",
        note: "By phone"
      },
      actor: admin
    )

    Scrub.run(admin_email: "staging@example.com", admin_password: "staging-pass-123456")

    # As whoever works on the clone does: the accounts above are anonymized.
    staging_admin = Accounts.get_user_by_email!("staging@example.com", authorize?: false)

    assert [%{grantor: nil, note: nil}] =
             CMS.list_consents_for!("post", cleared.id, actor: staging_admin)

    [cleared, uncleared] =
      Enum.map([cleared, uncleared], &CMS.get_post!(&1.id, actor: staging_admin))

    assert {:ok, %{state: :published}} = CMS.publish_post(cleared, %{}, actor: staging_admin)
    assert {:error, error} = CMS.publish_post(uncleared, %{}, actor: staging_admin)
    assert Exception.message(error) =~ "cannot publish without consent: reviewer_signoff"
  end
end
