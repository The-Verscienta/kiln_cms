defmodule Mix.Tasks.Kiln.Migrations.CheckTest do
  @moduledoc """
  The expand/contract migration gate (#1716).

  Every rule is asserted RED against a fixture that carries exactly that one
  defect, and GREEN against the additive shapes Ash codegen writes every day,
  so a rule that stops firing — or starts firing on ordinary migrations —
  fails here. The override marker is pinned both ways: it silences only the
  statement it sits on, and a malformed, unshipped or idle marker is itself a
  finding. `run/1` is driven against a real git repository, because "which
  files are new" is the part a unit test of the parser cannot see.
  """
  # `run/1` changes the working directory and swaps `Mix.shell/1`, both
  # process-global.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Kiln.Migrations.Check

  @version Version.parse!("0.12.0")

  defp rules(source, opts \\ []) do
    source
    |> Check.check_source(Keyword.put_new(opts, :version, @version))
    |> Enum.map(& &1.rule)
  end

  defp migration(up, extra \\ "") do
    """
    defmodule KilnCMS.Repo.Migrations.Fixture do
      use Ecto.Migration
    #{extra}
      def up do
    #{up}
      end

      def down do
        drop table(:whatever)
        alter table(:posts) do
          remove :anything
          modify :title, :integer, null: false
        end
      end
    end
    """
  end

  describe "red — each contract pattern, alone" do
    test "drop table" do
      assert [:drop_table] == rules(migration("drop table(:posts)"))
    end

    test "drop_if_exists table" do
      assert [:drop_table] == rules(migration("drop_if_exists table(:posts)"))
    end

    test "rename table" do
      assert [:rename] == rules(migration("rename table(:posts), to: table(:articles)"))
    end

    test "rename column" do
      assert [:rename] == rules(migration("rename table(:posts), :title, to: :headline"))
    end

    test "remove a column" do
      assert [:remove_column] ==
               rules(migration("alter table(:posts) do\n  remove :title\nend"))
    end

    test "remove_if_exists a column" do
      assert [:remove_column] ==
               rules(migration("alter table(:posts) do\n  remove_if_exists :title, :text\nend"))
    end

    test "modify changing the type, per `from:`" do
      up = "alter table(:posts) do\n  modify :views, :bigint, from: :integer\nend"
      assert [:type_change] == rules(migration(up))
    end

    test "modify changing the type, per the migration history" do
      up = "alter table(:posts) do\n  modify :views, :bigint\nend"
      assert [:type_change] == rules(migration(up), columns: %{{"posts", "views"} => ":integer"})
    end

    test "modify whose previous type is unknown" do
      up = "alter table(:posts) do\n  modify :views, :bigint\nend"

      assert [%{rule: :type_change, message: message}] =
               Check.check_source(migration(up), version: @version)

      assert message =~ "previous type is unknown"
    end

    test "modify to null: false" do
      up = "alter table(:posts) do\n  modify :title, :text, null: false\nend"
      assert [:set_not_null] == rules(migration(up), columns: %{{"posts", "title"} => ":text"})
    end

    test "add null: false without a default, on an existing table" do
      up = "alter table(:posts) do\n  add :kind, :text, null: false\nend"
      assert [:add_not_null] == rules(migration(up))
    end

    for {sql, label} <- [
          {"ALTER TABLE posts DROP COLUMN title", "DROP COLUMN"},
          {"DROP TABLE posts", "DROP TABLE"},
          {"drop view post_summaries", "DROP VIEW (lowercase)"},
          {"ALTER TABLE posts RENAME COLUMN title TO headline", "RENAME"},
          {"ALTER TABLE posts ALTER COLUMN views TYPE bigint", "ALTER COLUMN TYPE"},
          {"ALTER TABLE posts ALTER COLUMN views SET DATA TYPE bigint", "SET DATA TYPE"},
          {"ALTER TABLE posts ALTER COLUMN title SET NOT NULL", "SET NOT NULL"}
        ] do
      test "execute with #{label}" do
        assert [:raw_sql] == rules(migration(~s|execute("#{unquote(sql)}")|))
      end
    end

    test "execute with a heredoc, interpolated" do
      up = ~S'''
      execute """
      ALTER TABLE #{@table}
        DROP COLUMN title
      """
      '''

      assert [:raw_sql] == rules(migration(up))
    end

    test "execute/2 reads only the forward SQL" do
      assert [] == rules(migration(~s|execute("SELECT 1", "DROP TABLE posts")|))
      assert [:raw_sql] == rules(migration(~s|execute("DROP TABLE posts", "SELECT 1")|))
    end

    test "a non-concurrent index on a large table" do
      assert [:index_on_large_table] ==
               rules(migration(~s|create index(:posts, [:org_id], name: "posts_org_id_index")|))
    end

    test "a non-concurrent unique_index on a large table" do
      assert [:index_on_large_table] ==
               rules(migration(~s|create unique_index(:entries, [:slug])|))
    end

    test "concurrently: true without @disable_ddl_transaction" do
      assert [:concurrent_in_transaction] ==
               rules(migration(~s|create index(:posts, [:org_id], concurrently: true)|))
    end

    test "change/0 is the forward direction too" do
      source = """
      defmodule M do
        use Ecto.Migration
        def change do
          alter table(:posts) do
            remove :title
          end
        end
      end
      """

      assert [:remove_column] == rules(source)
    end

    test "a statement inside a `for` over table names is still checked" do
      up = """
      for t <- [:posts, :pages] do
        alter table(t) do
          remove :legacy
        end
      end
      """

      assert [:remove_column] == rules(migration(up))
    end

    test "every statement of a multi-op block is its own finding" do
      up = """
      alter table(:webhook_endpoints) do
        remove :secret
        modify :secret_encrypted, :binary, null: false
      end
      """

      assert [:remove_column, :set_not_null] ==
               rules(migration(up),
                 columns: %{{"webhook_endpoints", "secret_encrypted"} => ":binary"}
               )
    end
  end

  describe "the migration #1716 names" do
    test "20260919191545_drop_webhook_plaintext_secret would have been red" do
      path = "priv/repo/migrations/20260919191545_drop_webhook_plaintext_secret.exs"

      assert [:remove_column, :set_not_null] ==
               path
               |> File.read!()
               |> rules(file: path, columns: Check.columns_before_file(path))
    end
  end

  describe "green — additive shapes" do
    test "adding nullable and defaulted columns" do
      up = """
      alter table(:posts) do
        add :subtitle, :text
        add :kind, :text, null: false, default: "article"
        add :org_id, references(:organizations, type: :uuid, column: :id), null: true
      end
      """

      assert [] == rules(migration(up))
    end

    test "creating a table with NOT NULL columns and indexing it, even if its name is 'large'" do
      up = """
      create table(:posts, primary_key: false) do
        add :id, :uuid, null: false, primary_key: true
        add :title, :text, null: false
      end

      alter table(:posts) do
        add :org_id, :uuid, null: false
        modify :title, :citext, null: false
      end

      create index(:posts, [:org_id])
      """

      assert [] == rules(migration(up))
    end

    test "a concurrent index with the transaction disabled" do
      source =
        migration(
          ~s|create index(:posts, [:org_id], concurrently: true)|,
          "  @disable_ddl_transaction true\n  @disable_migration_lock true\n"
        )

      assert [] == rules(source)
    end

    test "a non-concurrent index on a table not listed as large" do
      assert [] == rules(migration(~s|create index(:menus, [:org_id])|))
    end

    test "modify keeping the type (a references change), per history and per `from:`" do
      up = """
      alter table(:posts) do
        modify :category_id, references(:categories, column: :id, type: :uuid)
        modify :views, :integer, from: {:integer, null: false}, null: false
        modify :title, :text, null: true
      end
      """

      assert [] ==
               rules(migration(up),
                 columns: %{
                   {"posts", "category_id"} => ":uuid",
                   {"posts", "title"} => ":text"
                 }
               )
    end

    test "a type the same migration added earlier is known" do
      up = """
      alter table(:posts) do
        add :views, :integer
      end

      alter table(:posts) do
        modify :views, :integer, default: 0
      end
      """

      assert [] == rules(migration(up))
    end

    test "dropping indexes, constraints and functions" do
      up = """
      drop_if_exists index(:posts, [:title])
      drop constraint(:posts, "posts_category_id_fkey")
      execute("DROP FUNCTION IF EXISTS kiln_touch() CASCADE")
      execute("DROP TRIGGER IF EXISTS posts_touch ON posts")
      """

      assert [] == rules(migration(up))
    end

    test "the down direction is never read" do
      assert [] == rules(migration(""))
    end

    test "the words in a string or a doc are not operations" do
      source = """
      defmodule M do
        @moduledoc "we remove :title and drop table(:posts) later"
        use Ecto.Migration
        def up do
          IO.puts("remove :title")
        end
      end
      """

      assert [] == rules(source)
    end
  end

  describe "the override marker" do
    @marker "# kiln:contract-ok since v0.11.0 — nothing reads posts.legacy after 0.11"

    test "above an alter block, covers every op in it" do
      up = """
      #{@marker}
      alter table(:posts) do
        remove :legacy
        remove :older
      end
      """

      assert [] == rules(migration(up))
    end

    test "above a single op inside a block" do
      up = """
      alter table(:posts) do
        #{@marker}
        remove :legacy
      end
      """

      assert [] == rules(migration(up))
    end

    test "trailing on the statement's line" do
      up = "alter table(:posts) do\n  remove :legacy #{@marker}\nend"
      assert [] == rules(migration(up))
    end

    test "covers only the statement it sits on" do
      up = """
      alter table(:posts) do
        #{@marker}
        remove :legacy
        remove :other
      end
      """

      assert [%{rule: :remove_column, line: line}] =
               Check.check_source(migration(up), version: @version)

      assert migration(up) |> String.split("\n") |> Enum.at(line - 1) =~ "remove :other"
    end

    test "a marker two statements up does not reach" do
      up = """
      #{@marker}
      drop table(:unrelated)
      drop table(:posts)
      """

      assert [:drop_table] == rules(migration(up))
    end

    test "the release it names may equal the current version" do
      up = """
      # kiln:contract-ok since v0.12.0 — 0.12.0 stopped reading it
      drop table(:posts)
      """

      assert [] == rules(migration(up))
    end

    test "accepts an ASCII dash" do
      up = """
      # kiln:contract-ok since v0.11.0 -- 0.11.0 stopped reading it
      drop table(:posts)
      """

      assert [] == rules(migration(up))
    end

    test "a contract marker does not excuse a lock on a large table" do
      up = """
      #{@marker}
      create index(:posts, [:org_id])
      """

      assert Enum.sort([:index_on_large_table, :unused_marker]) ==
               Enum.sort(rules(migration(up)))
    end

    test "kiln:lock-ok excuses the index build" do
      up = """
      # kiln:lock-ok — posts is at most a few thousand rows on every known site
      create index(:posts, [:org_id])
      """

      assert [] == rules(migration(up))
    end

    test "kiln:lock-ok does not excuse a contract step" do
      up = """
      # kiln:lock-ok — this is the wrong marker
      drop table(:posts)
      """

      assert Enum.sort([:drop_table, :unused_marker]) == Enum.sort(rules(migration(up)))
    end

    for {bad, why} <- [
          {"# kiln:contract-ok — no release named", "no since"},
          {"# kiln:contract-ok since v0.11.0", "no reason"},
          {"# kiln:contract-ok since 0.11.0 — no v", "no v prefix"},
          {"# kiln:contract-ok since vbanana — not a version", "unparseable version"},
          {"# kiln:lock-ok", "lock marker with no reason"}
        ] do
      test "a malformed marker is red (#{why}), and does not excuse the statement" do
        up = """
        #{unquote(bad)}
        drop table(:posts)
        """

        assert Enum.sort([:drop_table, :malformed_marker]) == Enum.sort(rules(migration(up)))
      end
    end

    test "a marker naming a release that has not shipped" do
      up = """
      # kiln:contract-ok since v1.0.0 — stops reading it in this same release
      drop table(:posts)
      """

      assert Enum.sort([:drop_table, :marker_unshipped]) == Enum.sort(rules(migration(up)))
    end

    test "a marker that excuses nothing" do
      up = """
      #{@marker}
      alter table(:posts) do
        add :subtitle, :text
      end
      """

      assert [:unused_marker] == rules(migration(up))
    end

    test "the marker text inside a string is not a marker" do
      up = """
      IO.puts("#{@marker}")
      drop table(:posts)
      """

      assert [:drop_table] == rules(migration(up))
    end
  end

  describe "in a patch release (ADR 0121)" do
    @marker "# kiln:contract-ok since v0.11.0 — nothing reads posts.legacy after 0.11"

    test "a contract marker excuses nothing: each op it covered is reported" do
      up = """
      #{@marker}
      alter table(:posts) do
        remove :legacy
        remove :older
      end
      """

      assert [] == rules(migration(up))
      assert [:contract_in_patch, :contract_in_patch] == rules(migration(up), patch: true)
    end

    test "an unmarked contract step keeps its own rule" do
      assert [:drop_table] == rules(migration("drop table(:posts)"), patch: true)
    end

    test "a lock marker still excuses an index build" do
      up = """
      # kiln:lock-ok — table is created empty in this same release
      create index(:entries, [:slug])
      """

      assert [:index_on_large_table] ==
               rules(migration("create index(:entries, [:slug])"), patch: true)

      assert [] == rules(migration(up), patch: true)
    end

    test "patch_base/1 is the previous patch of the line" do
      assert {:ok, "v1.18.1"} == Check.patch_base(Version.parse!("1.18.2"))
      assert {:ok, "v1.18.1"} == Check.patch_base(Version.parse!("1.18.2-rc.1"))
      assert :not_a_patch == Check.patch_base(Version.parse!("1.19.0"))
      assert :not_a_patch == Check.patch_base(Version.parse!("2.0.0-rc.1"))
    end
  end

  describe "large_tables/0" do
    # A row per published document and surface (#3933).
    test "covers the fired artifacts" do
      up = "create index(:published_artifacts, [:org_id, :fired_at])"

      assert [:index_on_large_table] == rules(migration(up))
    end

    test "names tables the core actually has" do
      snapshots = File.ls!("priv/resource_snapshots/repo")
      tables = Check.large_tables()

      assert length(tables) > 10

      for table <- tables, table != "oban_jobs" do
        assert table in snapshots, "#{table} is listed as large but has no resource snapshot"
      end
    end
  end

  describe "run/1 against a git repository" do
    setup do
      dir =
        Path.join(
          System.tmp_dir!(),
          "kiln-migrations-check-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(dir, "priv/repo/migrations"))
      File.mkdir_p!(Path.join(dir, "projects/demo/priv/repo/migrations"))

      File.write!(
        Path.join(dir, "mix.exs"),
        ~s|defmodule X.MixProject do\n  @version "0.12.0"\nend\n|
      )

      # Historical: breaks the policy, but predates the base, so it is exempt.
      File.write!(
        Path.join(dir, "priv/repo/migrations/20200101000000_old.exs"),
        migration("drop table(:ancient)")
      )

      git!(dir, ["init", "-q", "-b", "main"])
      git!(dir, ["add", "-A"])
      git!(dir, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "base"])

      previous_shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      on_exit(fn ->
        Mix.shell(previous_shell)
        File.rm_rf!(dir)
      end)

      %{dir: dir}
    end

    defp git!(dir, args) do
      {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
      out
    end

    defp run_in(dir, args), do: File.cd!(dir, fn -> Check.run(args) end)

    test "no new migrations is green, and the history is not re-judged", %{dir: dir} do
      run_in(dir, ["--base", "main"])
      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "0 new migration(s)"
    end

    test "an added core migration is red", %{dir: dir} do
      File.write!(
        Path.join(dir, "priv/repo/migrations/20300101000000_new.exs"),
        migration("alter table(:posts) do\n  remove :title\nend")
      )

      assert_raise Mix.Error, ~r/1 problem\(s\) in 1 migration/, fn ->
        run_in(dir, ["--base", "main"])
      end

      assert_received {:mix_shell, :error, [line]}
      assert line =~ "20300101000000_new.exs"
      assert line =~ "[remove_column]"
    end

    test "an added overlay migration is red, committed or not", %{dir: dir} do
      path = "projects/demo/priv/repo/migrations/20300101000001_overlay.exs"
      File.write!(Path.join(dir, path), migration("drop table(:example_things)"))

      assert_raise Mix.Error, fn -> run_in(dir, ["--base", "main"]) end
      assert_received {:mix_shell, :error, [line]}
      assert line =~ path

      git!(dir, ["add", "-A"])
      git!(dir, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "overlay"])

      assert_raise Mix.Error, fn -> run_in(dir, ["--base", "main~1"]) end
    end

    test "an edit to a migration already on the base is not 'added'", %{dir: dir} do
      File.write!(
        Path.join(dir, "priv/repo/migrations/20200101000000_old.exs"),
        migration("drop table(:ancient)\ndrop table(:another)")
      )

      run_in(dir, ["--base", "main"])
      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "0 new migration(s)"
    end

    test "a column's previous type comes from the history", %{dir: dir} do
      File.write!(
        Path.join(dir, "priv/repo/migrations/20200101000001_add.exs"),
        migration("alter table(:posts) do\n  add :views, :integer\nend")
      )

      git!(dir, ["add", "-A"])
      git!(dir, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "add"])

      File.write!(
        Path.join(dir, "priv/repo/migrations/20300101000000_same_type.exs"),
        migration("alter table(:posts) do\n  modify :views, :integer, default: 0\nend")
      )

      run_in(dir, ["--base", "main"])
      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "1 new migration(s), none breaks"

      File.write!(
        Path.join(dir, "priv/repo/migrations/20300101000000_same_type.exs"),
        migration("alter table(:posts) do\n  modify :views, :bigint\nend")
      )

      assert_raise Mix.Error, fn -> run_in(dir, ["--base", "main"]) end
      assert_received {:mix_shell, :error, [line]}
      assert line =~ "from :integer to :bigint"
    end

    test "--all judges the whole history", %{dir: dir} do
      assert_raise Mix.Error, fn -> run_in(dir, ["--all"]) end
      assert_received {:mix_shell, :error, [line]}
      assert line =~ "20200101000000_old.exs"
    end

    test "a base that does not resolve is an error, not a pass", %{dir: dir} do
      assert_raise Mix.Error, ~r/does not resolve/, fn ->
        run_in(dir, ["--base", "origin/nope"])
      end
    end

    # A patch release in the making: the base is tagged v0.12.0 and mix.exs
    # moves to 0.12.1.
    defp start_patch(dir, version \\ "0.12.1") do
      git!(dir, ["tag", "v0.12.0"])

      File.write!(
        Path.join(dir, "mix.exs"),
        ~s|defmodule X.MixProject do\n  @version "#{version}"\nend\n|
      )
    end

    @marked """
    # kiln:contract-ok since v0.11.0 — nothing reads posts.legacy after 0.11
    alter table(:posts) do
      remove :legacy
    end
    """

    test "--patch-release: a marked contract step is red in a patch release", %{dir: dir} do
      start_patch(dir)
      path = "priv/repo/migrations/20300101000000_contract.exs"
      File.write!(Path.join(dir, path), migration(@marked))

      # The same tree passes the per-PR check: the marker is well formed.
      run_in(dir, ["--base", "v0.12.0"])
      assert_received {:mix_shell, :info, [ok]}
      assert ok =~ "none breaks the running release"

      assert_raise Mix.Error, ~r/A patch release carries no contract-phase migration/, fn ->
        run_in(dir, ["--patch-release"])
      end

      assert_received {:mix_shell, :error, [line]}
      assert line =~ path
      assert line =~ "[contract_in_patch]"
      assert line =~ "does not excuse this in a patch release"
    end

    test "--patch-release: an additive migration is green, against the previous patch's tag",
         %{dir: dir} do
      start_patch(dir)

      File.write!(
        Path.join(dir, "priv/repo/migrations/20300101000000_add.exs"),
        migration("alter table(:posts) do\n  add :subtitle, :text\nend")
      )

      run_in(dir, ["--patch-release"])
      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "1 new migration(s), none breaks the running release"
    end

    test "--patch-release: a candidate of a patch is judged like the patch", %{dir: dir} do
      start_patch(dir, "0.12.1-rc.1")
      File.write!(Path.join(dir, "priv/repo/migrations/20300101000000_c.exs"), migration(@marked))

      assert_raise Mix.Error, fn -> run_in(dir, ["--patch-release"]) end
    end

    test "--patch-release: a minor release is not checked, and says so", %{dir: dir} do
      File.write!(Path.join(dir, "priv/repo/migrations/20300101000000_c.exs"), migration(@marked))

      run_in(dir, ["--patch-release"])
      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "0.12.0 is not a patch release"
    end

    test "--patch-release: fails when the previous patch's tag is not there", %{dir: dir} do
      File.write!(
        Path.join(dir, "mix.exs"),
        ~s|defmodule X.MixProject do\n  @version "0.12.1"\nend\n|
      )

      assert_raise Mix.Error, ~r/base ref "v0.12.0" does not resolve/, fn ->
        run_in(dir, ["--patch-release"])
      end
    end

    test "--patch-release takes no paths", %{dir: dir} do
      assert_raise Mix.Error, ~r/takes no paths/, fn ->
        run_in(dir, ["--patch-release", "priv/repo/migrations"])
      end
    end
  end

  describe "code outside the lexical up/change (#2736)" do
    # Each shape here used to pass as "none breaks the running release".

    defp line_of(source, line), do: source |> String.split("\n") |> Enum.at(line - 1)

    test "a statement in a helper `up` calls is judged, and reported at the helper" do
      source =
        migration(
          "drop_legacy()",
          "  defp drop_legacy, do: drop(table(:posts))\n"
        )

      assert [%{rule: :drop_table, line: line}] = Check.check_source(source, version: @version)
      assert line_of(source, line) =~ "defp drop_legacy"
    end

    test "`def up, do: helper()`, and a helper with an `alter` block" do
      source = """
      defmodule M do
        use Ecto.Migration
        def up, do: tidy_posts()

        defp tidy_posts do
          alter table(:posts) do
            remove :legacy
          end
        end
      end
      """

      assert [:remove_column] == rules(source)
    end

    test "helpers are followed transitively, through a capture, and in `change`" do
      source = """
      defmodule M do
        use Ecto.Migration
        def change do
          Enum.each([:posts, :pages], &drop_one/1)
        end

        defp drop_one(t), do: step(t)
        defp step(t) do
          alter table(t) do
            modify :views, :bigint, from: :integer
          end
        end
      end
      """

      assert [:type_change] == rules(source)
    end

    test "`__MODULE__.helper()` is a local call" do
      assert [:drop_table] ==
               rules(
                 migration(
                   "__MODULE__.drop_legacy()",
                   "  def drop_legacy, do: drop(table(:posts))\n"
                 )
               )
    end

    test "every clause of a helper is judged" do
      helpers = """
        defp step(:a), do: :ok
        defp step(:b), do: drop(table(:posts))
      """

      assert [:drop_table] == rules(migration("step(:a)\nstep(:b)", helpers))
    end

    test "recursion and cycles end, and a helper reached twice reports once" do
      helpers = """
        defp a(n) when n > 0 do
          b(n)
          a(n - 1)
          drop table(:posts)
        end

        defp a(_), do: :ok
        defp b(n), do: a(n)
      """

      assert [:drop_table] == rules(migration("a(3)\nb(2)\na(1)", helpers))
    end

    test "a helper `up` calls with only additive operations passes" do
      helpers = """
        defp expand do
          alter table(:posts) do
            add :subtitle, :text
          end

          create index(:menus, [:org_id])
          execute("UPDATE posts SET subtitle = title")
        end
      """

      assert [] == rules(migration("expand()", helpers))
    end

    test "a helper only `down` calls is not the forward direction" do
      source = """
      defmodule M do
        use Ecto.Migration
        def up, do: :ok
        def down, do: undo()
        defp undo, do: drop(table(:posts))
      end
      """

      assert [] == rules(source)
    end

    test "a marker in the helper, above the statement, excuses it" do
      helpers = """
        defp drop_legacy do
          # kiln:contract-ok since v0.11.0 — nothing reads posts after 0.11
          drop table(:posts)
        end
      """

      assert [] == rules(migration("drop_legacy()", helpers))
    end

    test "SQL a closure runs through repo().query! is judged" do
      up = ~S|execute(fn -> repo().query!("ALTER TABLE posts DROP COLUMN slug") end)|
      assert [:raw_sql] == rules(migration(up))
    end

    test "SQL a captured helper runs is judged; only the forward half of execute/2" do
      helpers = """
        defp destructive, do: repo().query!("DROP TABLE posts")
        defp harmless, do: repo().query!("SELECT 1")
      """

      assert [:raw_sql] == rules(migration("execute(&destructive/0, &harmless/0)", helpers))
      assert [] == rules(migration("execute(&harmless/0, &destructive/0)", helpers))
    end

    test "Ecto.Adapters.SQL.query! reads its second argument" do
      up = ~S|Ecto.Adapters.SQL.query!(repo(), "ALTER TABLE posts RENAME COLUMN a TO b", [])|
      assert [:raw_sql] == rules(migration(up))
    end

    test "SQL concatenated with <>: literal parts are read, a run-time part fails closed" do
      assert [:raw_sql] ==
               rules(migration(~S|execute("ALTER TABLE posts " <> "DROP COLUMN slug")|))

      assert [:unanalyzable] ==
               rules(migration(~S|execute("ALTER TABLE posts " <> action)|))
    end

    test "SQL from a module attribute or a helper returning a literal is read" do
      attr = ~s|  @drop "ALTER TABLE posts DROP COLUMN slug"\n  @add "SELECT 1"\n|
      assert [:raw_sql] == rules(migration("execute(@drop)", attr))
      assert [] == rules(migration("execute(@add)", attr))

      helper = ~s|  defp sql, do: "DROP TABLE posts"\n|
      assert [:raw_sql] == rules(migration("execute(sql())", helper))
      assert [:raw_sql] == rules(migration(~S|repo().query!(sql(), [])|, helper))
    end

    for {up, why} <- [
          {"execute(sql)", "execute of a variable"},
          {"execute(@missing)", "execute of an undefined attribute"},
          {"execute(build_sql(:posts))", "execute of a function this file does not define"},
          {~S|repo().query!(sql)|, "repo().query! of a variable"},
          {~S|execute(&Other.sql/0)|, "execute of a remote capture"},
          {~S|execute_file("priv/sql/drop.sql")|, "execute_file"},
          {"KilnCMS.Legacy.drop_posts()", "a call into another module"},
          {"Oban.Migration.up()", "a library's migration"},
          {~S|Code.eval_string("drop table(:posts)")|, "Code.eval_string"},
          {"apply(__MODULE__, :drop_legacy, [])", "apply"},
          {"Kernel.apply(__MODULE__, :drop_legacy, [])", "Kernel.apply"},
          {"fun.()", "an anonymous function"},
          {"mod.drop()", "a module held in a variable"}
        ] do
      test "fails closed: #{why}" do
        assert [:unanalyzable] == rules(migration(unquote(up)))
      end
    end

    test "fails closed on `use` or `import` of a module whose code is elsewhere" do
      assert [:unanalyzable] == rules(migration(":ok", "  import KilnCMS.Migrations\n"))
      assert [:unanalyzable] == rules(migration(":ok", "  use KilnCMS.Migration\n"))
      assert [] == rules(migration(":ok", "  import Ecto.Query\n"))
    end

    test "stdlib calls, the repo's data functions and field access are not flagged" do
      up = ~S"""
      for row <- repo().all(from(p in "posts", select: %{id: p.id})) do
        IO.puts(String.trim(to_string(row.id)))
      end

      repo().update_all("posts", set: [kind: "article"])
      Enum.each(~w(a b), &IO.puts/1)
      execute("UPDATE posts SET slug = '#{Kernel.to_string(:x)}'")
      """

      assert [] == rules(migration(up))
    end

    test "a contract marker excuses an unanalyzable statement, and only that one" do
      up = """
      # kiln:contract-ok since v0.11.0 — the scrub only rewrites job args
      KilnCMS.Mail.Scrub.run(repo())
      KilnCMS.Other.run()
      """

      assert [%{rule: :unanalyzable, line: line}] =
               Check.check_source(migration(up), version: @version)

      assert line_of(migration(up), line) =~ "KilnCMS.Other.run()"
    end

    test "a migration from the history that uses closures, captures and attributes reads" do
      path = "priv/repo/migrations/20260802202045_add_anchor_sequence.exs"

      # Its backfill-then-tighten predates the policy and was always reported;
      # the closure's SQL, the captures and `@backfill` add nothing.
      assert [:set_not_null] ==
               path
               |> File.read!()
               |> rules(file: path, columns: Check.columns_before_file(path))
    end
  end

  describe "reporting view pin (#2295)" do
    @viewed [viewed_tables: ["posts"]]
    @both [viewed_tables: ["posts", "pages"]]

    # A fixture with a `down` of its own: the shared one retypes `posts.title`,
    # which is itself a pinned column.
    defp pin_migration(up, down) do
      """
      defmodule KilnCMS.Repo.Migrations.PinFixture do
        use Ecto.Migration

        def up do
      #{up}
        end

        def down do
      #{down}
        end
      end
      """
    end

    defp pin_rules(up, opts \\ @viewed, down \\ "    :ok") do
      up
      |> pin_migration(down)
      |> rules(opts)
      |> Enum.filter(&(&1 == :reporting_view_pin))
    end

    defp drop_views(table),
      do:
        ~s|execute("DROP VIEW IF EXISTS kiln_reporting_v1.#{table}_field_values")\n| <>
          ~s|execute("DROP VIEW IF EXISTS kiln_reporting_v1.#{table}")\n|

    test "removing a viewed column is flagged" do
      assert [:reporting_view_pin] ==
               pin_rules("alter table(:posts) do\n  remove :title\nend")
    end

    test "retyping a viewed column is flagged" do
      assert [:reporting_view_pin] ==
               pin_rules("alter table(:posts) do\n  modify :slug, :text, from: :string\nend")
    end

    test "renaming a viewed column is flagged" do
      assert [:reporting_view_pin] == pin_rules("rename table(:posts), :slug, to: :handle")
    end

    test "a column no view reads, or a table with no view, is not a pin" do
      assert [] == pin_rules("alter table(:posts) do\n  remove :excerpt\nend")
      assert [] == pin_rules("alter table(:tags) do\n  remove :title\nend")
      assert [] == pin_rules("alter table(:posts) do\n  remove :title\nend", [])
    end

    test "a contract marker does not excuse a pin" do
      up = """
      # kiln:contract-ok since v0.1.0 - nothing reads it
      alter table(:posts) do
        remove :title
      end
      """

      assert [:reporting_view_pin] == pin_rules(up)
    end

    test "dropping the view and its field-values twin earlier in the migration clears it" do
      up = drop_views("posts") <> "alter table(:posts) do\n  remove :title\nend\n"
      assert [] == pin_rules(up)
    end

    test "dropping only one of the two views does not" do
      change = "alter table(:posts) do\n  remove :title\nend\n"

      assert [:reporting_view_pin] ==
               pin_rules(~s|execute("DROP VIEW IF EXISTS kiln_reporting_v1.posts")\n| <> change)

      assert [:reporting_view_pin] ==
               pin_rules(
                 ~s|execute("DROP VIEW IF EXISTS kiln_reporting_v1.posts_field_values")\n| <>
                   change
               )
    end

    test "dropping the views after the change does not" do
      up = "alter table(:posts) do\n  remove :title\nend\n" <> drop_views("posts")
      assert [:reporting_view_pin] == pin_rules(up)
    end

    test "the down is checked, and a drop in up does not excuse it" do
      change = "alter table(:posts) do\n  remove :title\nend\n"

      assert [:reporting_view_pin] == pin_rules(drop_views("posts") <> change, @viewed, change)

      assert [] ==
               pin_rules(drop_views("posts") <> change, @viewed, drop_views("posts") <> change)

      assert [:reporting_view_pin] == pin_rules("    :ok", @viewed, change)
    end

    test "the Ash shape: views dropped, column changed, views re-created" do
      up = drop_views("posts") <> "alter table(:posts) do\n  remove :title\nend\n"
      assert [] == pin_rules(up, @viewed, up)
    end

    for {sql, label} <- [
          {"ALTER TABLE posts DROP COLUMN title", "DROP COLUMN"},
          {"ALTER TABLE posts DROP COLUMN IF EXISTS \\\"title\\\"",
           "DROP COLUMN IF EXISTS, quoted"},
          {"alter table public.posts rename column slug to handle", "RENAME COLUMN"},
          {"ALTER TABLE ONLY posts RENAME slug TO handle", "RENAME without COLUMN"},
          {"ALTER TABLE posts ALTER COLUMN slug TYPE text", "ALTER COLUMN TYPE"},
          {"ALTER TABLE posts ALTER COLUMN slug SET DATA TYPE text", "SET DATA TYPE"},
          {"ALTER TABLE posts ADD COLUMN x int, DROP COLUMN title", "among other actions"}
        ] do
      test "raw #{label} on a viewed column is flagged" do
        sql = unquote(sql)
        assert [:reporting_view_pin] == pin_rules(~s|execute("#{sql}")|)
      end
    end

    test "raw SQL on a column no view reads, or an unrelated alteration, is not a pin" do
      for sql <- [
            "ALTER TABLE posts DROP COLUMN excerpt",
            "ALTER TABLE posts ALTER COLUMN excerpt TYPE text",
            "ALTER TABLE posts ALTER COLUMN title SET NOT NULL",
            "ALTER TABLE posts RENAME TO articles",
            "ALTER TABLE tags DROP COLUMN title"
          ] do
        assert [] == pin_rules(~s|execute("#{sql}")|), sql
      end
    end

    test "raw SQL is cleared by dropping both views earlier in the same function" do
      up = drop_views("posts") <> ~s|execute("ALTER TABLE posts DROP COLUMN title")|
      assert [] == pin_rules(up)

      assert [:reporting_view_pin] ==
               pin_rules("    :ok", @viewed, ~s|execute("ALTER TABLE posts DROP COLUMN title")|)
    end

    # A fixture whose `up` calls helpers (#2736).
    defp pin_helpers_rules(up, helpers) do
      """
      defmodule KilnCMS.Repo.Migrations.PinHelperFixture do
        use Ecto.Migration

        def up do
      #{up}
        end

        def down, do: :ok
      #{helpers}
      end
      """
      |> rules(@viewed)
      |> Enum.filter(&(&1 == :reporting_view_pin))
    end

    @helpers """
      defp drop_views do
        execute("DROP VIEW IF EXISTS kiln_reporting_v1.posts_field_values")
        execute("DROP VIEW IF EXISTS kiln_reporting_v1.posts")
      end

      defp change_posts do
        alter table(:posts) do
          remove :title
        end
      end

      defp raw_change do
        execute(fn -> repo().query!("ALTER TABLE posts DROP COLUMN title") end)
      end
    """

    test "a viewed column changed in a helper is flagged, in the DSL and in a closure" do
      assert [:reporting_view_pin] == pin_helpers_rules("change_posts()", @helpers)
      assert [:reporting_view_pin] == pin_helpers_rules("raw_change()", @helpers)
    end

    test "views dropped by a helper count in the order the helpers are called" do
      assert [] == pin_helpers_rules("drop_views()\nchange_posts()", @helpers)
      assert [] == pin_helpers_rules("drop_views()\nraw_change()", @helpers)
      assert [:reporting_view_pin] == pin_helpers_rules("change_posts()\ndrop_views()", @helpers)
    end

    test "a helper `down` calls is checked too" do
      source = pin_migration("    :ok", "    undo()") |> String.replace(~r/end\s*\z/, "")

      source =
        source <>
          "  defp undo do\n    alter table(:posts) do\n      remove :title\n    end\n  end\nend\n"

      assert [:reporting_view_pin] ==
               source |> rules(@viewed) |> Enum.filter(&(&1 == :reporting_view_pin))
    end

    test "the field_definitions and type_definitions columns the views read are pinned" do
      for {table, col} <- [
            {"field_definitions", "private"},
            {"field_definitions", "link_of_id"},
            {"field_definitions", "type_definition_id"},
            {"type_definitions", "path_segment"},
            {"type_definitions", "name"}
          ] do
        assert [:reporting_view_pin] ==
                 pin_rules("alter table(:#{table}) do\n  remove :#{col}\nend"),
               "#{table}.#{col}"
      end

      assert [:reporting_view_pin] ==
               pin_rules("rename table(:field_definitions), :name, to: :key")

      assert [:reporting_view_pin] ==
               pin_rules(~s|execute("ALTER TABLE type_definitions ALTER COLUMN id TYPE text")|)
    end

    test "a definition-table column no view reads, or no views at all, is not a pin" do
      assert [] == pin_rules("alter table(:field_definitions) do\n  remove :label\nend")
      assert [] == pin_rules("alter table(:type_definitions) do\n  remove :icon\nend")
      assert [] == pin_rules("alter table(:field_definitions) do\n  remove :private\nend", [])
    end

    test "a definition-table pin needs every viewed table's pair dropped" do
      change = "alter table(:field_definitions) do\n  remove :private\nend\n"

      assert [:reporting_view_pin] == pin_rules(drop_views("posts") <> change, @both)
      assert [] == pin_rules(drop_views("posts") <> drop_views("pages") <> change, @both)
    end

    test "a column name is pinned by its own table: posts.name is no field_definitions.name" do
      assert [] == pin_rules("alter table(:posts) do\n  remove :name\nend")
      assert [] == pin_rules("alter table(:field_definitions) do\n  remove :title\nend")
    end

    test "the task's column lists equal the ones the views are built from" do
      assert Enum.sort(Check.reporting_pinned_columns()) ==
               Enum.sort(KilnCMS.Reporting.ViewSql.pinned_columns())

      other = KilnCMS.Reporting.ViewSql.pinned_other_columns()

      assert Map.keys(Check.reporting_pinned_other_columns()) |> Enum.sort() ==
               Enum.sort(Map.keys(other))

      for {table, cols} <- other do
        assert Enum.sort(cols) == Enum.sort(Check.reporting_pinned_other_columns()[table])
      end
    end
  end
end
