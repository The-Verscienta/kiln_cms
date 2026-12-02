defmodule KilnCMS.Backups.Restore.MigrationsTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Migrations` (part of #2226): the versions this
  release ships, listed from files by Ecto's own rule, and how a dump's
  compare with them. No database.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Restore.Migrations

  @moduletag :tmp_dir

  defp touch!(dir, name) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "raise \"never loaded\"")
  end

  test "lists by Ecto's rule, subdirectories included, without loading a file", %{tmp_dir: dir} do
    for name <- ~w(1_one.exs 20240101000000_two.exs nested/deep/30_three.exs 4_not_a_migration.ex
                   5.exs 6-six.exs notes.exs seven_7.exs README.md .formatter.exs),
        do: touch!(dir, name)

    assert Migrations.in_paths([dir]) == {:ok, MapSet.new([1, 30, 20_240_101_000_000])}
  end

  test "agrees with Ecto on this release's own files" do
    path = Application.app_dir(:kiln_cms, "priv/repo/migrations")

    # What Ecto does with each file (`Ecto.Migrator.extract_migration_info/1`,
    # which is private).
    expected =
      for file <- Path.wildcard(Path.join([path, "**", "*.exs"])),
          {version, "_" <> _name} <- [Integer.parse(Path.rootname(Path.basename(file)))],
          into: MapSet.new(),
          do: version

    assert MapSet.size(expected) > 100
    assert Migrations.release() == {:ok, expected}
    assert Migrations.paths() == [path]
    assert Migrations.paths() == [Ecto.Migrator.migrations_path(KilnCMS.Repo)]
  end

  test "every repo Kiln migrates is the one a dump holds" do
    assert Application.fetch_env!(:kiln_cms, :ecto_repos) == [KilnCMS.Repo]
  end

  test "refuses a repeated version or name, within and across paths", %{tmp_dir: dir} do
    a = Path.join(dir, "a")
    b = Path.join(dir, "b")
    touch!(a, "1_one.exs")
    touch!(b, "1_other.exs")
    assert Migrations.in_paths([a, b]) == {:error, :duplicate_migrations}

    File.rm!(Path.join(b, "1_other.exs"))
    touch!(b, "2_one.exs")
    assert Migrations.in_paths([a, b]) == {:error, :duplicate_migrations}
  end

  test "no files, or no directory, is an error rather than an empty release", %{tmp_dir: dir} do
    assert Migrations.in_paths([dir]) == {:error, :no_migrations}
    assert Migrations.in_paths([Path.join(dir, "absent")]) == {:error, :no_migrations}
  end

  describe "compare/2" do
    defp set(list), do: MapSet.new(list)

    test "splits what this release doesn't have into newer and not newer" do
      assert Migrations.compare(set([10, 15, 20, 31, 40]), set([10, 20, 30])) == %{
               newer: [31, 40],
               unknown: [15],
               pending: [30]
             }
    end

    test "only the highest number never decides" do
      # Same newest version, different sets.
      assert %{unknown: [15], newer: []} = Migrations.compare(set([10, 15, 30]), set([10, 30]))
      # Older than the newest, and unknown all the same.
      assert %{unknown: [5], newer: []} = Migrations.compare(set([5]), set([10, 30]))
    end

    test "equal sets differ in nothing" do
      assert Migrations.compare(set([1, 2]), set([2, 1])) ==
               %{newer: [], unknown: [], pending: []}
    end
  end
end
