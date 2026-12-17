defmodule KilnCMSWeb.EnumerationNewsletterCeilingTest do
  @moduledoc """
  The newsletter sign-up page says nothing about an address in any state of
  the hourly ceilings on confirmation mail (`KilnCMS.Mail.AnonymousCeiling`).

  `KilnCMSWeb.EnumerationNewsletterTest` compares a pending, confirmed or
  unsubscribed address with a new one while the ceilings are off. Here the
  same comparison runs with the ceilings on, open, full for the site and full
  for the instance, and the pages must also be the same from one state to the
  next: a withheld mail is not a different answer.

  Not `async: true`: the ceilings are switched on through application config.
  """
  use KilnCMSWeb.ConnCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.EnumerationAssertions

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.AnonymousCeilingFixtures
  alias KilnCMS.Mail.AnonymousCeiling
  alias KilnCMS.Newsletter

  @moduletag :capture_log

  @limit 1_000

  setup do
    AnonymousCeilingFixtures.enable!(site_hourly: @limit, instance_hourly: @limit * 10)
  end

  defp address(tag), do: "#{tag}-#{System.unique_integer([:positive])}@example.com"

  defp subscribed(status) do
    email = address(Atom.to_string(status))
    sub = Newsletter.subscribe!(%{email: email}, authorize?: false)

    case status do
      :pending -> :ok
      :confirmed -> {:ok, _} = Newsletter.confirm_subscriber(sub, authorize?: false)
      :unsubscribed -> {:ok, _} = Newsletter.unsubscribe_subscriber(sub, authorize?: false)
    end

    email
  end

  defp post_subscribe(email) do
    build_conn()
    |> post(~p"/newsletter/subscribe", %{"email" => email})
  end

  defp mailed?(email) do
    [worker: KilnCMS.Mail.DeliveryWorker]
    |> all_enqueued()
    |> Enum.any?(&match?([_name, ^email], &1.args["to"]))
  end

  # Fills the window `scope` names, so every sign-up from here on is withheld
  # there.
  defp fill(:open), do: :ok

  defp fill(:site) do
    %{site: bucket, window: window} = AnonymousCeiling.buckets(:newsletter)
    org_id = KilnCMS.Accounts.default_org_id()
    {:allow, _} = ThrottleStore.hit(bucket, org_id, window, @limit * 100, @limit)
    :ok
  end

  defp fill(:instance) do
    %{instance: bucket, window: window} = AnonymousCeiling.buckets(:newsletter)
    key = AnonymousCeiling.instance_key()
    {:allow, _} = ThrottleStore.hit(bucket, key, window, @limit * 100, @limit * 10)
    :ok
  end

  for state <- [:open, :site, :instance], status <- [:pending, :confirmed, :unsubscribed] do
    test "with the ceiling #{state}, a #{status} address and a new one get the same page" do
      known = subscribed(unquote(status))
      unknown = address("new")
      fill(unquote(state))

      seen =
        assert_indistinguishable(
          fn -> post_subscribe(known) end,
          fn -> post_subscribe(unknown) end,
          [known, unknown]
        )

      assert seen.status == 200
      assert seen.body =~ "Check your inbox for a confirmation link"
    end
  end

  test "the page is the same whether the mail went or a ceiling withheld it" do
    seen =
      for state <- [:open, :site, :instance] do
        email = address("state")
        fill(state)
        {observe(post_subscribe(email), [email]), mailed?(email)}
      end

    assert [{same, true}, {same, false}, {same, false}] = seen
  end
end
