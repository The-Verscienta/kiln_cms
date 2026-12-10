defmodule Mix.Tasks.Kiln.ChangelogCondenseTest do
  @moduledoc """
  `mix kiln.changelog --condense` and `--check` run end to end against a
  scratch `CHANGELOG.md`.

  These are the release-cut paths `docs/releasing.md` sends people down, and
  each case is a defect found by running them: an entry in the shape `--check`
  recommends crashed `--condense`, a `### Breaking` list collapsed to its first
  item, two entries sharing a lead lost one long form on the second run, and a
  condensed entry could fail the cap `--condense` exists to meet.

  Not async: the task reads and writes relative paths, so each test changes the
  VM's working directory.
  """
  use ExUnit.Case, async: false

  alias Mix.Tasks.Kiln.Changelog
  alias Mix.Tasks.Kiln.Update

  @moduletag :tmp_dir

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  defp write_changelog!(dir, body) do
    File.write!(Path.join(dir, "CHANGELOG.md"), "# Changelog\n\n" <> body)
  end

  defp condense!(dir), do: File.cd!(dir, fn -> Changelog.run(["--condense"]) end)
  defp check!(dir), do: File.cd!(dir, fn -> Changelog.run(["--check"]) end)
  defp verify!(dir, ref), do: File.cd!(dir, fn -> Changelog.run(["--verify", ref]) end)
  defp read!(dir, path), do: File.read!(Path.join(dir, path))

  defp commit!(dir, subject) do
    for args <- [~w[add -A], ~w[-c user.name=t -c user.email=t@t commit -qm] ++ [subject]] do
      {_out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    end
  end

  defp write_archive!(dir, body) do
    File.mkdir_p!(Path.join(dir, "docs/changelog"))

    File.write!(
      Path.join(dir, "docs/changelog/v0.9.0.md"),
      "# KilnCMS 0.9.0 — full release notes\n\n" <> body
    )
  end

  # Everything --condense writes, so "a second run changes nothing" is one `==`.
  # Globbed relative to `dir`, since the tmp_dir path is built from the test
  # name and can contain glob syntax.
  defp snapshot(dir) do
    File.cd!(dir, fn ->
      ["CHANGELOG.md" | Path.wildcard("docs/**/*.md")]
      |> Map.new(&{&1, File.read!(&1)})
    end)
  end

  defp summary_lines(changelog, needle) do
    changelog
    |> String.split("\n\n")
    |> Enum.find(&String.contains?(&1, needle))
    |> String.split("\n")
    |> Enum.reject(&String.match?(&1, ~r/^\s*\(\[(?:#\d+|long form)\]\(/))
  end

  test "an entry written the way --check recommends condenses, twice", %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [Unreleased]

    ### Fixed

    - **Short fix.** ([#12](https://github.com/The-Verscienta/kiln_cms/issues/12))

    - **Long form with a link.** See
      [#40](https://github.com/The-Verscienta/kiln_cms/issues/40) for the history.
    """)

    condense!(dir)
    first = snapshot(dir)
    condense!(dir)

    assert snapshot(dir) == first
    assert read!(dir, "CHANGELOG.md") =~ "- **Short fix.**"
    assert read!(dir, "docs/changelog/unreleased.md") =~ "for the history."
    check!(dir)
  end

  test "a Breaking list keeps one summary per item", %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [0.9.0] - 2026-09-20

    ### Breaking

    - `POST /api/a` answers 200 where it answered 201.
    - `POST /api/b` now requires a `code` field.
    """)

    condense!(dir)
    changelog = read!(dir, "CHANGELOG.md")

    refute changelog =~ "- - "
    # What an operator moving the pin is shown, which is the point of the section.
    [{_, [{"Breaking", printed}]}] =
      Update.upgrade_notes(changelog, Version.parse!("0.8.0"), Version.parse!("0.9.0"))

    assert printed =~ "`POST /api/a` answers 200"
    assert printed =~ "`POST /api/b` now requires"
  end

  # Known issues are written at the release cut, like Upgrade notes: one note
  # per issue, each carrying the issue it links. They lead the release's
  # change sections, and the operator moving a pin to this release sees them.
  test "a Known issues section condenses, passes --check and is printed", %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [0.9.0] - 2026-09-20

    ### Added

    - **A feature.** ([#7](https://github.com/The-Verscienta/kiln_cms/pull/7))

    ### Known issues

    - **Exporting a site with more than 10,000 entries times out.** Export in
      batches with `--since` until the fix ships; the workaround keeps every
      entry. ([#41](https://github.com/The-Verscienta/kiln_cms/issues/41))

    - **The media grid flickers in Safari 18.**
      ([#42](https://github.com/The-Verscienta/kiln_cms/issues/42))
    """)

    condense!(dir)
    first = snapshot(dir)
    condense!(dir)
    assert snapshot(dir) == first
    check!(dir)

    changelog = read!(dir, "CHANGELOG.md")
    [_, after_known] = String.split(changelog, "### Known issues")
    assert after_known =~ "### Added"
    assert changelog =~ "**Exporting a site with more than 10,000 entries times out.**"
    assert read!(dir, "docs/changelog/v0.9.0.md") =~ "Export in"

    [{_, [{"Known issues", printed}]}] =
      Update.upgrade_notes(changelog, Version.parse!("0.8.0"), Version.parse!("0.9.0"))

    assert printed =~ "10,000 entries times out"
    assert printed =~ "flickers in Safari 18"
  end

  test "a list inside a bold-lead note stays with that note", %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [0.9.0] - 2026-09-20

    ### Upgrade notes

    **Check the endpoint.** Two smaller contract notes:

    - Errors carry a stable `code`.
    - Send `code` as a string.
    """)

    condense!(dir)
    changelog = read!(dir, "CHANGELOG.md")

    assert changelog =~ "**Check the endpoint.**"
    refute changelog =~ "Errors carry a stable"
    assert read!(dir, "docs/changelog/v0.9.0.md") =~ "Errors carry a stable `code`."
  end

  test "entries sharing a lead keep their own long forms across runs", %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [0.9.0] - 2026-09-20

    ### Fixed

    - **Typo fixes.** The editor toolbar
      said "Bodl" instead of "Bold".

    - **Typo fixes.** The sign-in page
      said "Pasword" instead of "Password".

    ### Security

    - **Typo fixes.** The audit log
      said "Adit" instead of "Audit".
    """)

    condense!(dir)
    first = snapshot(dir)
    condense!(dir)
    archive = read!(dir, "docs/changelog/v0.9.0.md")

    assert snapshot(dir) == first

    assert ~w(typo-fixes typo-fixes-1 typo-fixes-2) ==
             ~r/<a id="([^"]+)"/ |> Regex.scan(archive) |> Enum.map(&List.last/1)

    for word <- ~w(Bodl Pasword Adit), do: assert(archive =~ word)
    check!(dir)
  end

  # Two summaries naming one anchor was green under `--check` and only failed
  # the *second* `--condense` — the archive by then held two blocks under one
  # `<a id>`, in a file nobody had edited by hand, and whoever condensed next
  # inherited it. So the rule reads the summaries, where the fix is one link.
  test "two summaries linking one long form fail --check", %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [0.9.0] - 2026-09-20

    ### Upgrade notes

    - **Existing accounts keep the sidebar they had.**
      ([long form](docs/changelog/v0.9.0.md#sidebar-presets))

    ### Added

    - **Sidebar presets.**
      ([long form](docs/changelog/v0.9.0.md#sidebar-presets))
    """)

    write_archive!(dir, """
    ## Added

    <a id="sidebar-presets"></a>

    - **Sidebar presets.** Each user picks one.

      **Upgrading:** the column backfills to the sidebar the account had.
    """)

    assert_raise Mix.Error, fn -> check!(dir) end
    assert_received {:mix_shell, :error, [message]}
    assert message =~ "2 summaries link the same long form"
    assert message =~ "docs/changelog/v0.9.0.md#sidebar-presets"
    assert message =~ "under Upgrade notes, Added"
  end

  # The fix that rule asks for: the upgrade note gets an anchor and a block of
  # its own, and the pair then survives the runs the shared anchor could not.
  test "a long form per summary condenses twice and passes --check", %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [0.9.0] - 2026-09-20

    ### Upgrade notes

    - **Existing accounts keep the sidebar they had.**
      ([long form](docs/changelog/v0.9.0.md#sidebar-presets-upgrading))

    ### Added

    - **Sidebar presets.**
      ([long form](docs/changelog/v0.9.0.md#sidebar-presets))
    """)

    write_archive!(dir, """
    ## Upgrade notes

    <a id="sidebar-presets-upgrading"></a>

    **Upgrading:** the column backfills to the sidebar the account had.

    ## Added

    <a id="sidebar-presets"></a>

    - **Sidebar presets.** Each user picks one.
    """)

    check!(dir)
    condense!(dir)
    first = snapshot(dir)
    condense!(dir)

    assert snapshot(dir) == first
    check!(dir)

    archive = read!(dir, "docs/changelog/v0.9.0.md")
    assert archive =~ "backfills to the sidebar the account had"
    assert archive =~ "Each user picks one."
  end

  # A known issue still open at the next release is carried forward as the
  # summary the earlier release wrote, linking that release's archive (#3404).
  defp carried_forward_changelog(link) do
    """
    ## [0.9.0] - 2026-09-20

    ### Known issues

    - **The media grid flickers in Safari 18.**
      ([#42](https://github.com/The-Verscienta/kiln_cms/issues/42) · [long form](#{link}))

    ### Fixed

    - **A fix.** ([#43](https://github.com/The-Verscienta/kiln_cms/pull/43))

    ## [0.8.0] - 2026-09-01

    ### Known issues

    - **The media grid flickers in Safari 18.**
      ([#42](https://github.com/The-Verscienta/kiln_cms/issues/42) · [long form](docs/changelog/v0.8.0.md#media-grid-flicker))
    """
  end

  defp write_v080_archive!(dir) do
    File.mkdir_p!(Path.join(dir, "docs/changelog"))

    File.write!(Path.join(dir, "docs/changelog/v0.8.0.md"), """
    # KilnCMS 0.8.0 — full release notes

    ## Known issues

    <a id="media-grid-flicker"></a>

    - **The media grid flickers in Safari 18.** It redraws on every scroll
      event; turn off smooth scrolling until the fix ships.
    """)
  end

  describe "a condensed entry whose long form is in another archive file" do
    test "is read from the file its link names, and keeps that link", %{tmp_dir: dir} do
      write_changelog!(
        dir,
        carried_forward_changelog("docs/changelog/v0.8.0.md#media-grid-flicker")
      )

      write_v080_archive!(dir)

      condense!(dir)
      first = snapshot(dir)
      condense!(dir)

      assert snapshot(dir) == first
      check!(dir)

      [section_090, _section_080] = String.split(read!(dir, "CHANGELOG.md"), "## [0.8.0]")
      assert section_090 =~ "[long form](docs/changelog/v0.8.0.md#media-grid-flicker)"
      refute section_090 =~ "v0.9.0.md#media-grid-flicker"
      assert read!(dir, "docs/changelog/v0.8.0.md") =~ "turn off smooth scrolling"
      refute read!(dir, "docs/changelog/v0.9.0.md") =~ "media-grid-flicker"
    end

    test "stops when the named file lacks the anchor", %{tmp_dir: dir} do
      write_changelog!(dir, carried_forward_changelog("docs/changelog/v0.8.0.md#no-such-issue"))
      write_v080_archive!(dir)
      before = snapshot(dir)

      assert_raise Mix.Error, ~r/already condensed, but its long form/, fn -> condense!(dir) end
      assert snapshot(dir) == before
    end

    test "stops when the named file does not exist", %{tmp_dir: dir} do
      write_changelog!(
        dir,
        carried_forward_changelog("docs/changelog/v0.7.0.md#media-grid-flicker")
      )

      write_v080_archive!(dir)
      before = snapshot(dir)

      assert_raise Mix.Error, ~r/already condensed, but its long form/, fn -> condense!(dir) end
      assert snapshot(dir) == before
    end

    # `docs/releasing.md` renames `unreleased.md` by hand at the cut, which
    # leaves every summary linking a file that is gone; its blocks are in the
    # release's own archive now, and the links follow them there.
    test "falls back to the release's archive when the named file was renamed away",
         %{tmp_dir: dir} do
      write_changelog!(dir, """
      ## [0.9.0] - 2026-09-20

      ### Fixed

      - **Widget export writes one file per locale.**
        ([#44](https://github.com/The-Verscienta/kiln_cms/pull/44) · [long form](docs/changelog/unreleased.md#widget-export))
      """)

      write_archive!(dir, """
      ## Fixed

      <a id="widget-export"></a>

      - **Widget export writes one file per locale.** So a translator can take
        one without the others.
      """)

      condense!(dir)

      assert read!(dir, "CHANGELOG.md") =~
               "[long form](docs/changelog/v0.9.0.md#widget-export)"

      assert read!(dir, "docs/changelog/v0.9.0.md") =~ "So a translator can take"
      check!(dir)
    end
  end

  # With no pull request to link, a summary still has to link somewhere, or
  # `--check` fails what `--condense` wrote.
  test "an entry with no reference links its long form", %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [0.9.0] - 2026-09-20

    ### Fixed

    - A single sentence with no reference of its own.
    """)

    condense!(dir)

    assert read!(dir, "CHANGELOG.md") =~ "[long form](docs/changelog/v0.9.0.md#"
    check!(dir)
  end

  # The release-cut order `docs/releasing.md` gives: `--condense`, then
  # `--verify`. A summary condensed before its merge had a number gets the pull
  # request on the next run, beside its long-form link. That is navigation, not
  # prose, so `--verify` must not read it as a lost paragraph — and must still
  # catch a sentence dropped from the long form.
  test "--verify accepts a pull request --condense attributed, not a dropped sentence",
       %{tmp_dir: dir} do
    write_changelog!(dir, """
    ## [Unreleased]

    ### Added

    - **Widget export writes one file per locale.** Each locale gets its own file,
      so a translator can take one without the others.
    """)

    condense!(dir)
    {_out, 0} = System.cmd("git", ~w[init -q], cd: dir, stderr_to_stdout: true)
    commit!(dir, "Add widget export (#1450)")
    assert read!(dir, "CHANGELOG.md") =~ "\n  ([long form](docs/changelog/unreleased.md#"

    condense!(dir)

    assert read!(dir, "CHANGELOG.md") =~
             "([#1450](https://github.com/The-Verscienta/kiln_cms/issues/1450) · [long form]("

    verify!(dir, "HEAD")
    assert_received {:mix_shell, :info, ["No loss: " <> _]}

    archive = "docs/changelog/unreleased.md"

    File.write!(
      Path.join(dir, archive),
      String.replace(read!(dir, archive), "so a translator", "")
    )

    assert_raise Mix.Error, ~r/1 paragraph\(s\) .* no destination/, fn -> verify!(dir, "HEAD") end
  end

  # #3653: with --condense broken for several releases, the first working run
  # rewrote every section since — archives, known issues, preambles. A tagged
  # release is shipped and is never edited; only Unreleased and the section
  # being cut (no tag until the release commit is tagged) are condensed.
  test "a tagged release is written back byte for byte, archive untouched", %{tmp_dir: dir} do
    released = """
    ## [0.9.0] - 2026-09-20

    What's new: [docs/whats-new/v0.9.md](docs/whats-new/v0.9.md).

    ### Known issues

    - **Exports time out on large sites.** Split the export by type until it is
      fixed, which needs the new batching code. ([#7](https://github.com/The-Verscienta/kiln_cms/issues/7))

    ### Fixed

    - **A released entry keeps its long form.** It was never condensed, and a
      later run must not do it now. ([#8](https://github.com/The-Verscienta/kiln_cms/issues/8))
    """

    pending = """
    ## [Unreleased]

    ### Fixed

    - **Unreleased fix.** It explains itself at length, over a second sentence.
      ([#11](https://github.com/The-Verscienta/kiln_cms/issues/11))

    ## [0.10.0] - 2026-10-01

    ### Added

    - **The release being cut.** Its tag goes on the commit this run is part of.
      ([#10](https://github.com/The-Verscienta/kiln_cms/issues/10))

    """

    write_changelog!(dir, pending <> released)

    write_archive!(dir, "Hand-written, and not in the shape --condense writes.\n")

    {_out, 0} = System.cmd("git", ~w[init -q], cd: dir, stderr_to_stdout: true)
    commit!(dir, "Release 0.9.0 (#9)")
    {_out, 0} = System.cmd("git", ~w[tag v0.9.0], cd: dir, stderr_to_stdout: true)

    before = snapshot(dir)
    condense!(dir)
    changelog = read!(dir, "CHANGELOG.md")

    assert changelog =~ released
    assert read!(dir, "docs/changelog/v0.9.0.md") == before["docs/changelog/v0.9.0.md"]

    assert changelog =~ "Long form: [docs/changelog/v0.10.0.md]"
    assert changelog =~ "Long form: [docs/changelog/unreleased.md]"
    refute changelog =~ "Long form: [docs/changelog/v0.9.0.md]"
    assert_received {:mix_shell, :info, [msg]}
    assert msg =~ "Condensed 2 release(s)"
    assert msg =~ "Left 1 tagged release(s) as written."

    check!(dir)
  end

  describe "the Unreleased cap after --condense" do
    test "a three-line opening passes, since the links line is not prose", %{tmp_dir: dir} do
      lead = "**" <> String.trim(String.duplicate("word ", 38)) <> ".**"

      write_changelog!(dir, """
      ## [Unreleased]

      ### Fixed

      - #{lead} Then
        the reasoning follows.
      """)

      condense!(dir)

      assert length(summary_lines(read!(dir, "CHANGELOG.md"), "word word")) == 3
      check!(dir)
    end

    # --condense never rewrites the author's opening, so its advice has to
    # change once there is nothing left for it to move.
    test "a longer opening fails, and says to shorten the lead", %{tmp_dir: dir} do
      lead = "**" <> String.trim(String.duplicate("word ", 70)) <> ".**"

      write_changelog!(dir, """
      ## [Unreleased]

      ### Fixed

      - #{lead} Then
        the reasoning follows.
      """)

      condense!(dir)

      assert_raise Mix.Error, fn -> check!(dir) end
      assert_received {:mix_shell, :error, [message]}
      assert message =~ "Shorten the bold lead"
    end
  end

  # Every reader of a bullet section goes through `bullets/1`, which keeps `- `
  # entries and their indented continuations only. Anything else used to pass
  # --check as "no entries" and be deleted by --condense (#2732).
  describe "text that belongs to no entry" do
    @link "([#7](https://github.com/The-Verscienta/kiln_cms/issues/7))"

    for {shape, body, line, text} <- [
          {"a paragraph", "A fix written as a paragraph. (#7)\n", 7,
           "A fix written as a paragraph. (#7)"},
          {"a `* ` bullet", "* **Star bullet.** (#7)\n", 7, "* **Star bullet.** (#7)"},
          {"an unindented continuation", "- **Fix.** It wraps\nonto a bare line. (#7)\n", 8,
           "onto a bare line. (#7)"}
        ] do
      test "#{shape} fails --check, naming the section and line", %{tmp_dir: dir} do
        write_changelog!(dir, "## [Unreleased]\n\n### Fixed\n\n" <> unquote(body))

        assert_raise Mix.Error, fn -> check!(dir) end
        assert_received {:mix_shell, :error, [message]}
        assert message =~ "Unreleased / Fixed: 1 line(s) belong to no entry."
        assert message =~ "line #{unquote(line)}: #{unquote(text)}"
      end

      test "#{shape} stops --condense before it writes anything", %{tmp_dir: dir} do
        write_changelog!(dir, "## [Unreleased]\n\n### Fixed\n\n" <> unquote(body))
        before = snapshot(dir)

        assert_raise Mix.Error, ~r/Nothing was written/, fn -> condense!(dir) end
        assert snapshot(dir) == before
        assert read!(dir, "CHANGELOG.md") =~ unquote(text)
      end
    end

    test "a stray line in an older release is reported on its own line number",
         %{tmp_dir: dir} do
      write_changelog!(dir, """
      ## [Unreleased]

      ### Fixed

      - **Fine.** #{@link}

      ## [0.9.0] - 2026-09-20

      ### Added

      - **Fine too.** #{@link}
      Dropped.
      """)

      assert_raise Mix.Error, fn -> check!(dir) end
      assert_received {:mix_shell, :error, [message]}
      assert message =~ "0.9.0 / Added: 1 line(s) belong to no entry."
      assert message =~ "line 14: Dropped."
    end

    test "the forms that are entries still pass, and prose sections keep their prose",
         %{tmp_dir: dir} do
      write_changelog!(dir, """
      ## [Unreleased]

      A release preamble is prose, and stays.

      ### Upgrade notes

      **Run the migration first.** It rewrites a column. (#7)

      Then restart. This paragraph continues the note.

      ### Known issues

      **Exports time out on large sites.** Split the export. (#7)

      ### Fixed

      - **Wrapped.** The entry wraps
        onto an indented line. #{@link}
      - **Adjacent.** No blank line before it. #{@link}

      - **Separated.** A blank line before it. #{@link}

      ## [0.9.0] - 2026-09-20

      ### Fixed

      - **Released.** A released entry has no line cap. #{@link}

        And a second, indented paragraph.
      """)

      check!(dir)
      condense!(dir)
      check!(dir)

      assert read!(dir, "docs/changelog/v0.9.0.md") =~ "And a second, indented paragraph."
      assert read!(dir, "docs/changelog/unreleased.md") =~ "Then restart."
      assert read!(dir, "CHANGELOG.md") =~ "A release preamble is prose, and stays."
    end
  end
end
