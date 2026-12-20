defmodule KilnCMS.ReadbackConsumersTest do
  @moduledoc """
  A publish, an edit and a withdrawal, read back from three consumer
  architectures (#3951), through the real webhook, the real artifact endpoint
  and the real worker. Only the two network hops are stubbed.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.ReadbackFixtures

  alias KilnCMS.CMS
  alias KilnCMS.ReadbackConsumers, as: Consumers

  setup do
    admin = user(:admin)
    endpoint = endpoint!(admin)
    target = target!(endpoint, admin)
    %{admin: admin, target: target, secret: CMS.WebhookEndpoint.secret(endpoint)}
  end

  defp fire, do: Oban.drain_queue(queue: :firing, with_scheduled: true, with_recursion: true)

  defp deliver_all do
    fire()
    deliver()
  end

  defp published!(ctx) do
    page = page!(ctx.admin)
    deliver_all()
    page
  end

  defp states(check), do: Enum.map(check.observations, & &1.state)

  describe "rendered per request" do
    test "is right at the first look", ctx do
      Consumers.start(:request_time, ctx.secret)
      page = published!(ctx)
      assert {:ok, %{state: :verified, looks: 1}} = look(last_check(page))

      page = CMS.update_page!(page, %{title: "Corrected"}, actor: ctx.admin)
      deliver_all()
      assert {:ok, %{state: :verified, kind: :update, looks: 1}} = look(last_check(page))

      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver_all()
      {_, check} = look(last_check(page))
      assert {:ok, %{state: :verified, kind: :withdraw}} = look(age_looks(check))
    end

    test "is stale while Kiln itself has not fired the edit yet", ctx do
      Consumers.start(:request_time, ctx.secret)
      page = published!(ctx)
      look(last_check(page))

      page = CMS.update_page!(page, %{title: "Corrected"}, actor: ctx.admin)
      deliver()
      # The artifact is still the old one, and so is its `updated_at`.
      assert {{:snooze, _}, %{state: :stale} = check} = look(last_check(page))

      fire()
      assert {:ok, %{state: :verified}} = look(check)
    end
  end

  describe "cached, revalidated behind the reader" do
    test "is stale at the first look after an edit and right at the second", ctx do
      Consumers.start(:cached, ctx.secret)
      page = published!(ctx)
      assert {:ok, %{state: :verified}} = look(last_check(page))

      page = CMS.update_page!(page, %{title: "Corrected"}, actor: ctx.admin)
      deliver_all()
      assert {{:snooze, _}, check} = look(last_check(page))
      assert {:ok, check} = look(check)
      assert states(check) == [:stale, :verified]

      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver_all()
      {_, check} = look(last_check(page))
      {_, check} = look(check)
      assert {:ok, check} = look(age_looks(check))
      assert states(check) == [:stale, :unsupported, :verified]
    end
  end

  describe "a static site, rebuilt later" do
    test "is acknowledged and stale until the build runs", ctx do
      site = Consumers.start(:static, ctx.secret)
      page = published!(ctx)

      assert %{state: :acknowledged} = check = last_check(page)
      # A page that was never built is a 404.
      assert {{:snooze, _}, %{state: :stale} = check} = look(check)
      Consumers.build(site)
      assert {:ok, %{state: :verified}} = look(check)

      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver_all()
      assert %{state: :acknowledged} = check = last_check(page)
      {_, check} = look(check)
      {_, check} = look(check)
      assert states(check) == [:stale, :stale]

      Consumers.build(site)
      {_, check} = look(check)
      assert {:ok, %{state: :verified} = check} = look(age_looks(check))
      assert check.last_stale_at
    end

    test "one that marks withdrawn pages instead of removing them", ctx do
      CMS.update_readback_target!(ctx.target, %{withdrawal_condition: :marker}, actor: ctx.admin)
      site = Consumers.start(:static, ctx.secret, withdrawn: :marker)
      page = published!(ctx)
      Consumers.build(site)
      look(last_check(page))

      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver_all()
      assert {{:snooze, _}, %{state: :stale} = check} = look(last_check(page))
      Consumers.build(site)
      assert {:ok, %{state: :verified}} = look(check)
    end
  end
end
