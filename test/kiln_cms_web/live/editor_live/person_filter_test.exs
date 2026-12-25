defmodule KilnCMSWeb.EditorLive.PersonFilterTest do
  @moduledoc """
  The content list's person picker without a socket (#3937): the labels, what
  a search matches, which conditions take a person, and the roster it reads.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMSWeb.ContentEditor.Shared
  alias KilnCMSWeb.EditorLive.PersonFilter

  @owner %{name: "owner", field_type: :user, multiple: false}
  @owners %{name: "owners", field_type: :user, multiple: true}
  @note %{name: "note", field_type: :string, multiple: false}

  defp uniq, do: System.unique_integer([:positive])

  defp account(name, email, id \\ Ecto.UUID.generate()),
    do: %{id: id, name: name, email: email}

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{email: "pf-#{uniq()}@example.com", hashed_password: "x", role: role},
        attrs
      )
    )
  end

  defp labels(roster), do: Enum.map(roster.people, & &1.label)

  describe "labels" do
    test "a name, or the email of a person without one" do
      named = account("Alex Kim", "alex@example.com")
      unnamed = account(nil, "Sam@Example.com")
      blank = account("", "blank@example.com")
      roster = PersonFilter.build([named, unnamed, blank])

      assert PersonFilter.label(roster, named.id) == "Alex Kim"
      assert PersonFilter.label(roster, unnamed.id) == "Sam@Example.com"
      assert PersonFilter.label(roster, blank.id) == "blank@example.com"
      assert Enum.map(roster.people, & &1.named?) == [true, false, false]
    end

    test "an id off the roster, a non-id and no roster all read the same" do
      roster = PersonFilter.build([account("Alex Kim", "alex@example.com")])

      for {people, id} <- [
            {roster, Ecto.UUID.generate()},
            {roster, "not-an-id"},
            {roster, nil},
            {nil, Ecto.UUID.generate()}
          ] do
        assert PersonFilter.label(people, id) == "Unknown person"
        assert PersonFilter.chip_label(people, id, 40) == "Unknown person"
        refute PersonFilter.member?(people, id)
      end
    end

    test "people of one name are told apart by an id prefix, never an email" do
      a = account("Alex Kim", "a@example.com", "a3f90000-0000-4000-8000-000000000001")
      b = account("Alex Kim", "b@example.com", "b7c10000-0000-4000-8000-000000000002")
      other = account("Robin", "robin@example.com")
      roster = PersonFilter.build([a, b, other])

      assert PersonFilter.label(roster, a.id) == "Alex Kim (a3f9)"
      assert PersonFilter.label(roster, b.id) == "Alex Kim (b7c1)"
      assert PersonFilter.label(roster, other.id) == "Robin"
      refute Enum.any?(labels(roster), &(&1 =~ "@"))
    end

    test "the prefix grows until it tells them apart" do
      a = account("Alex Kim", "a@example.com", "a3f90000-0000-4000-8000-000000000001")
      b = account("Alex Kim", "b@example.com", "a3f91000-0000-4000-8000-000000000002")
      roster = PersonFilter.build([a, b])

      assert PersonFilter.label(roster, a.id) == "Alex Kim (a3f90)"
      assert PersonFilter.label(roster, b.id) == "Alex Kim (a3f91)"
    end

    test "a name that copies a suffixed label, or someone's email, still ends up unique" do
      a = account("Alex Kim", "first@other.example", "a3f90000-0000-4000-8000-000000000001")
      b = account("Alex Kim", "b@example.com", "b7c10000-0000-4000-8000-000000000002")
      copy = account("Alex Kim (a3f9)", "c@example.com", "c0de0000-0000-4000-8000-000000000003")
      unnamed = account(nil, "sam@example.com", "d00d0000-0000-4000-8000-000000000004")

      mimic =
        account("sam@example.com", "mimic@other.example", "e11e0000-0000-4000-8000-000000000005")

      roster = PersonFilter.build([a, b, copy, unnamed, mimic])
      all = labels(roster)

      assert length(Enum.uniq(all)) == 5
      assert PersonFilter.label(roster, b.id) == "Alex Kim (b7c1)"
      assert PersonFilter.label(roster, unnamed.id) == "sam@example.com (d00d)"
      assert PersonFilter.label(roster, mimic.id) == "sam@example.com (e11e)"
      # No label carries an address the person did not put in their own name.
      refute Enum.any?(all, &(&1 =~ "other.example"))
    end

    test "a chip cuts the name and keeps the suffix whole" do
      long = String.duplicate("Alexandria ", 6)
      a = account(long, "a@example.com", "a3f90000-0000-4000-8000-000000000001")
      b = account(long, "b@example.com", "b7c10000-0000-4000-8000-000000000002")
      roster = PersonFilter.build([a, b])

      chip = PersonFilter.chip_label(roster, a.id, 40)
      assert String.length(chip) == 40
      assert String.ends_with?(chip, " (a3f9)")
      assert PersonFilter.chip_label(roster, b.id, 40) != chip
    end
  end

  describe "search/2" do
    setup do
      alex = account("Alex Kim", "alex.kim@example.com")
      robin = account("Robin Vale", "robin@example.com")
      unnamed = account(nil, "nameless@example.com")
      %{roster: PersonFilter.build([alex, robin, unnamed]), alex: alex, robin: robin}
    end

    defp found(roster, query), do: roster |> PersonFilter.search(query) |> elem(0) |> labels_of()
    defp labels_of(people), do: Enum.map(people, & &1.label)

    test "a blank query lists everyone, in the roster's order", %{roster: roster} do
      assert found(roster, "") == ["Alex Kim", "Robin Vale", "nameless@example.com"]
      assert found(roster, "   ") == ["Alex Kim", "Robin Vale", "nameless@example.com"]
      assert found(roster, nil) == ["Alex Kim", "Robin Vale", "nameless@example.com"]
    end

    test "part of a name matches, whatever its case", %{roster: roster} do
      assert found(roster, "KIM") == ["Alex Kim"]
      assert found(roster, " vale ") == ["Robin Vale"]
    end

    test "a named person is found by their whole email only", %{roster: roster} do
      assert found(roster, "Alex.Kim@Example.com ") == ["Alex Kim"]
      assert found(roster, "alex.kim@example.co") == []
      assert found(roster, "alex.kim") == []
      assert found(roster, "@example.com") == ["nameless@example.com"]
    end

    test "a person without a name is found by part of the email that is their label",
         %{roster: roster} do
      assert found(roster, "nameless") == ["nameless@example.com"]
    end

    test "an option is an id, a label and a folded email, never an account", %{roster: roster} do
      {[first | _], 0} = PersonFilter.search(roster, "")
      assert first |> Map.keys() |> Enum.sort() == [:email, :id, :label, :named?]
    end

    test "at most twenty are listed; the rest are counted" do
      people = for n <- 1..27, do: account("Person #{n}", "p#{n}@example.com")
      roster = PersonFilter.build(people)

      assert {shown, 7} = PersonFilter.search(roster, "")
      assert length(shown) == PersonFilter.max_options()
      assert {[_one], 0} = PersonFilter.search(roster, "Person 27")
      assert PersonFilter.search(nil, "x") == {[], 0}
    end
  end

  describe "picker?/2" do
    test "a person field's value ops, not its count or emptiness test" do
      assert PersonFilter.picker?(@owner, "eq")
      refute PersonFilter.picker?(@owner, "null")
      assert PersonFilter.picker?(@owners, "has")
      assert PersonFilter.picker?(@owners, "has_none")
      refute PersonFilter.picker?(@owners, "count")
      refute PersonFilter.picker?(@owners, "null")
    end

    test "not an op the field does not offer, another type, or a forged shape" do
      refute PersonFilter.picker?(@owner, "has")
      refute PersonFilter.picker?(@owners, "eq")
      refute PersonFilter.picker?(@owner, "contains")
      refute PersonFilter.picker?(@note, "eq")
      refute PersonFilter.picker?(%{name: "r", field_type: :reference, multiple: false}, "eq")
      refute PersonFilter.picker?(%{name: "m", field_type: :media, multiple: false}, "eq")
      refute PersonFilter.picker?(nil, "eq")
      refute PersonFilter.picker?(@owner, nil)
      refute PersonFilter.picker?(@owner, ["eq"])
    end
  end

  describe "roster/2" do
    # The queries this process runs inside `fun`: the handler is global, so it
    # reports only its own process's (the roster read runs in the caller).
    defp user_reads(fun) do
      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test and metadata[:source] == "users", do: send(test, {id, :read})
        end,
        nil
      )

      result = fun.()
      :telemetry.detach(id)

      reads =
        Stream.repeatedly(fn ->
          receive do
            {^id, :read} -> :read
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(& &1)
        |> length()

      {result, reads}
    end

    test "nil, with no read, when no field is a person field" do
      org = Accounts.default_org()

      assert {nil, 0} = user_reads(fn -> PersonFilter.roster(org, [@note]) end)
      assert {nil, 0} = user_reads(fn -> PersonFilter.roster(org, []) end)
      # The same probe sees the read a person field asks for.
      assert {%{people: _}, 1} = user_reads(fn -> PersonFilter.roster(org, [@owner]) end)
    end

    test "the site's people: not another site's, not an erased account" do
      org = Accounts.default_org()

      other =
        Ash.Seed.seed!(Organization, %{name: "Other #{uniq()}", slug: "pf-other-#{uniq()}"})

      here = user(:editor, %{name: "Here Person"})
      viewer = user(:viewer, %{name: "Viewer Person"})
      elsewhere = user(:editor, %{name: "Elsewhere Person"})

      Ash.Seed.seed!(OrgMembership, %{
        user_id: elsewhere.id,
        organization_id: other.id,
        role: :editor
      })

      erased = user(:editor, %{name: "Erased Person", anonymized_at: DateTime.utc_now()})

      roster = PersonFilter.roster(org, [@note, @owner])

      assert PersonFilter.member?(roster, here.id)
      assert PersonFilter.member?(roster, viewer.id)
      refute PersonFilter.member?(roster, elsewhere.id)
      refute PersonFilter.member?(roster, erased.id)
      assert PersonFilter.label(roster, elsewhere.id) == PersonFilter.label(roster, erased.id)

      # And the other site's roster is the mirror image.
      there = PersonFilter.roster(other, [@owners])
      assert PersonFilter.member?(there, elsewhere.id)
      refute PersonFilter.member?(there, here.id)
    end

    test "offers exactly the people the editor's person input does" do
      org = Accounts.default_org()
      user(:editor, %{name: "Zed"})
      user(:viewer, %{name: nil})
      user(:admin, %{name: "Amy"})

      people = Shared.site_people(org, [@owner])
      roster = PersonFilter.roster(org, [@owner])

      assert Enum.map(roster.people, & &1.id) == Enum.map(people, &elem(&1, 1))
      assert labels(roster) == Enum.map(people, &elem(&1, 0))

      # `site_people/2` is what it was before it was built on `site_roster/2`.
      assert people ==
               org
               |> KilnCMS.Accounts.Scoping.users_with_tier([:admin, :editor, :viewer])
               |> Enum.sort_by(&Shared.user_label/1)
               |> Enum.map(&{Shared.user_label(&1), &1.id})

      assert Shared.site_people(org, [@note]) == []
      assert Shared.site_roster(org, [@note]) == []
    end
  end
end
