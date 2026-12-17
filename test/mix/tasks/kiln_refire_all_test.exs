defmodule Mix.Tasks.Kiln.RefireAllTest do
  @moduledoc "`mix kiln.refire_all` scoped to one site (#2584)."
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Firing.FireWorker
  alias Mix.Tasks.Kiln.RefireAll

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    here = site(%{custom_domain: "here-#{System.unique_integer([:positive])}.example.test"})
    there = site()
    %{here: here, mine: page(here), there: there, theirs: page(there)}
  end

  defp site(attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.Organization,
      Map.merge(
        %{
          name: "Refire Site",
          slug: "refire-#{System.unique_integer([:positive])}",
          status: :active
        },
        attrs
      )
    )
  end

  defp page(org) do
    Ash.Seed.seed!(
      KilnCMS.CMS.Page,
      %{title: "P", slug: "p-#{System.unique_integer([:positive])}", state: :published},
      tenant: org.id
    )
  end

  defp fired_ids do
    for %{args: %{"id" => id}} <- all_enqueued(worker: FireWorker), do: id
  end

  test "--org sweeps that site only", %{here: here, mine: mine} do
    RefireAll.run(["--org", here.id])
    assert fired_ids() == [mine.id]
    assert [%{args: args}] = all_enqueued(worker: FireWorker)
    refute Map.has_key?(args, "announce")
  end

  test "--site takes a slug or a custom domain, and --notify still applies",
       %{here: here, mine: mine} do
    RefireAll.run(["--site", here.slug, "--notify"])
    assert [%{args: %{"id" => id, "announce" => "delivery"}}] = all_enqueued(worker: FireWorker)
    assert id == mine.id

    KilnCMS.Repo.delete_all(Oban.Job)

    RefireAll.run(["--site", String.upcase(here.custom_domain)])
    assert fired_ids() == [mine.id]
  end

  test "without a scope every site is swept", %{mine: mine, theirs: theirs} do
    RefireAll.run([])
    assert mine.id in fired_ids()
    assert theirs.id in fired_ids()
  end

  test "an unknown site, a malformed id or both options are refused" do
    assert_raise Mix.Error, ~r/No site with id/, fn ->
      RefireAll.run(["--org", Ecto.UUID.generate()])
    end

    assert_raise Mix.Error, ~r/No site with id/, fn -> RefireAll.run(["--org", "nope"]) end

    assert_raise Mix.Error, ~r/No site with slug or custom domain/, fn ->
      RefireAll.run(["--site", "no-such-site"])
    end

    assert_raise Mix.Error, ~r/not both/, fn ->
      RefireAll.run(["--org", Ecto.UUID.generate(), "--site", "x"])
    end

    assert fired_ids() == []
  end
end
