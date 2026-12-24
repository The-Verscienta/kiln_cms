defmodule KilnCMS.TriggeredAtomColumnsTest do
  @moduledoc """
  No plain `:atom` column on a resource an AshOban trigger runs on (#3508).

  A trigger's worker loads the whole row, so one plain `:atom` column holding a
  value a newer release added makes the job fail on every attempt, and the
  scheduler queue it again, for as long as the row exists. It doesn't matter
  whether the trigger's `where` reads that column. `KilnCMS.Types.KnownAtom`
  loads the row instead (`docs/releasing.md`, "New values in an atom column").

  This walks every triggered resource of the core domains, so a new one, or a
  new column on one, is covered without anyone listing it.
  """
  use ExUnit.Case, async: true

  # The core's own domains, as `config/config.exs` lists them. A project adds
  # its domains after these in its own config.
  @core_domains [
    KilnCMS.Accounts,
    KilnCMS.CMS,
    KilnCMS.Analytics,
    KilnCMS.Firing,
    KilnCMS.History,
    KilnCMS.SearchIndex,
    KilnCMS.Mail,
    KilnCMS.Notifications,
    KilnCMS.Newsletter,
    KilnCMS.Automation,
    KilnCMS.Billing,
    KilnCMS.Backups,
    KilnCMS.Federation,
    KilnCMS.Experiments,
    KilnCMS.Social,
    KilnCMS.Security
  ]

  # Still plain `:atom`, to be converted by the two parts of #3508 that follow.
  # This list only shrinks: a new column belongs in `KnownAtom`, not here.
  #
  #   * `:part_c` — each needs its readers audited first (a deny-list reads an
  #     unknown value as "not that one"), and some are public API enums.
  #   * `:part_d` — grants authority or visibility: each needs the proof that
  #     an unknown value grants nothing.
  @exceptions %{
    "KilnCMS.Accounts.IdempotentRequest.status" => :part_c,
    "KilnCMS.Billing.WebhookEvent.provider" => :part_c,
    "KilnCMS.Billing.WebhookEvent.status" => :part_c,
    "KilnCMS.CMS.ContentRelease.state" => :part_c,
    "KilnCMS.CMS.Entry.expiry_action" => :part_c,
    "KilnCMS.CMS.Page.expiry_action" => :part_c,
    "KilnCMS.CMS.Post.expiry_action" => :part_c,
    "KilnCMS.Accounts.Invitation.role" => :part_d,
    "KilnCMS.Accounts.OrgMembership.audiences" => :part_d,
    "KilnCMS.Accounts.OrgMembership.granted_role" => :part_d,
    "KilnCMS.Accounts.OrgMembership.role" => :part_d,
    "KilnCMS.Accounts.OrgMembership.status" => :part_d,
    "KilnCMS.Accounts.User.audiences" => :part_d,
    "KilnCMS.Accounts.User.granted_role" => :part_d,
    "KilnCMS.Accounts.User.role" => :part_d,
    "KilnCMS.CMS.Entry.audience" => :part_d,
    "KilnCMS.CMS.Entry.state" => :part_d,
    "KilnCMS.CMS.Page.audience" => :part_d,
    "KilnCMS.CMS.Page.state" => :part_d,
    "KilnCMS.CMS.Post.audience" => :part_d,
    "KilnCMS.CMS.Post.state" => :part_d
  }

  defp triggered_resources do
    @core_domains
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
    |> Enum.filter(&(AshOban in Spark.extensions(&1) and triggers(&1) != []))
  end

  defp triggers(resource), do: AshOban.Info.oban_triggers(resource)

  defp plain_atom_columns(resource) do
    for attribute <- Ash.Resource.Info.attributes(resource),
        attribute.type in [Ash.Type.Atom, {:array, Ash.Type.Atom}],
        do: "#{inspect(resource)}.#{attribute.name}"
  end

  test "the core domains are all configured" do
    assert @core_domains -- Application.get_env(:kiln_cms, :ash_domains) == []
  end

  test "the walk finds the triggered resources" do
    resources = triggered_resources()

    for resource <- [
          KilnCMS.Accounts.User,
          KilnCMS.CMS.Page,
          KilnCMS.CMS.WebhookDelivery,
          KilnCMS.CMS.SiteBranding,
          KilnCMS.Security.AlertDispatch
        ] do
      assert resource in resources, "#{inspect(resource)} is not in the walk"
    end
  end

  test "every atom column of a triggered resource is a KnownAtom, or a listed exception" do
    found = triggered_resources() |> Enum.flat_map(&plain_atom_columns/1) |> Enum.sort()
    listed = @exceptions |> Map.keys() |> Enum.sort()

    assert found == listed, """
    Plain `:atom` columns on resources an AshOban trigger runs on.

    Not allowed: #{inspect(found -- listed)}
    Listed, but converted or gone (delete the entry): #{inspect(listed -- found)}

    A value a newer release writes into one of these fails the trigger's worker
    on every attempt. Use `KilnCMS.Types.KnownAtom`, give each reader a branch
    for `KilnCMS.Types.UnknownAtom`, and have a trigger that reads the column
    name the values it handles (docs/releasing.md, "New values in an atom
    column").
    """
  end

  test "an exception says which part of #3508 converts it" do
    assert Enum.all?(Map.values(@exceptions), &(&1 in [:part_c, :part_d]))
  end

  defmodule Fixture do
    @moduledoc false
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Simple

    attributes do
      uuid_primary_key :id
      attribute :plain, :atom, constraints: [one_of: [:a, :b]]
      attribute :list, {:array, :atom}, constraints: [items: [one_of: [:a, :b]]]
      attribute :known, KilnCMS.Types.KnownAtom, constraints: [one_of: [:a, :b]]
      attribute :known_list, {:array, KilnCMS.Types.KnownAtom}
      attribute :text, :string
    end
  end

  # The detector is what could rot silently.
  test "a new plain atom column, single or a list, is caught, with or without one_of" do
    assert plain_atom_columns(Fixture) == [
             "#{inspect(Fixture)}.plain",
             "#{inspect(Fixture)}.list"
           ]
  end
end
