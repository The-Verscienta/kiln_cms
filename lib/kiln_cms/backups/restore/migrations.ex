defmodule KilnCMS.Backups.Restore.Migrations do
  @moduledoc """
  The migration versions this release ships, and how a dump's compare with
  them, for the restore preflight (part of #2226).

  The versions come from file names alone. `Ecto.Migrator.migrations/1` isn't
  used: it creates `schema_migrations` when it's missing, takes the migration
  lock and waits for it with no limit. Nothing here connects to a database or
  loads a migration.

  `bin/migrate` runs one directory for `KilnCMS.Repo`, subdirectories
  included. The image build copies an overlay's migrations into it
  (`projects/<name>/priv`), so they are counted too.
  """

  @type versions :: MapSet.t(integer())
  @type error :: :no_migrations | :duplicate_migrations

  @doc """
  The directories `bin/migrate` runs: what `Ecto.Migrator.migrations_path/1`
  answers for `KilnCMS.Repo`. Loads no repo configuration, so it works
  whatever state the database settings are in.
  """
  @spec paths() :: [Path.t()]
  def paths do
    priv = :kiln_cms |> Application.get_env(KilnCMS.Repo, []) |> Keyword.get(:priv, "priv/repo")
    [Application.app_dir(:kiln_cms, Path.join(priv, "migrations"))]
  end

  @doc "The versions of every migration file this release ships."
  @spec release() :: {:ok, versions()} | {:error, error()}
  def release, do: in_paths(paths())

  @doc """
  The versions in `paths`, by Ecto's rule: `**/*.exs` whose name is a whole
  number, `_` and a name. As Ecto does, refuses a version or name used twice.
  No migrations is an error: every version in a dump would look newer.
  """
  @spec in_paths([Path.t()]) :: {:ok, versions()} | {:error, error()}
  def in_paths(paths) do
    found =
      for path <- paths,
          file <- Path.wildcard(Path.join([path, "**", "*.exs"])),
          {version, "_" <> name} <- [
            file |> Path.basename() |> Path.rootname() |> Integer.parse()
          ],
          do: {version, name}

    {versions, names} = Enum.unzip(found)

    cond do
      found == [] -> {:error, :no_migrations}
      Enum.uniq(versions) != versions -> {:error, :duplicate_migrations}
      Enum.uniq(names) != names -> {:error, :duplicate_migrations}
      true -> {:ok, MapSet.new(versions)}
    end
  end

  @doc """
  How the versions in a dump compare with the release's, as sets:

    * `newer`: not in this release, and above its newest version.
    * `unknown`: not in this release, but not above its newest. For example,
      a plugin that was removed.
    * `pending`: in this release and not in the dump.

  Each is sorted. `release` must not be empty (`in_paths/1` never returns an
  empty set).
  """
  @spec compare(versions(), versions()) :: %{
          newer: [integer()],
          unknown: [integer()],
          pending: [integer()]
        }
  def compare(dump, release) do
    newest = Enum.max(release)

    {newer, unknown} =
      dump |> MapSet.difference(release) |> Enum.sort() |> Enum.split_with(&(&1 > newest))

    %{
      newer: newer,
      unknown: unknown,
      pending: release |> MapSet.difference(dump) |> Enum.sort()
    }
  end
end
