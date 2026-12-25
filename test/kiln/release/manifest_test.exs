defmodule Kiln.Release.ManifestTest do
  @moduledoc """
  The release manifest an updater reads (ADR 0121).

  The properties that matter are the careful defaults: a release that declares
  nothing may not be applied unattended and has no automatic way back, and a
  declaration that would loosen either is refused unless the release really is
  what it claims.
  """
  use ExUnit.Case, async: true

  alias Kiln.Release.Manifest

  @released_at ~U[2027-01-06 14:00:00Z]

  @changelog """
  # Changelog

  ## [Unreleased]

  ### Added

  - **Something new.**

  ## [1.19.1] - 2027-01-06

  ### Security

  - **A fix.** (GHSA-5jwh-j265-xrf8, and again GHSA-5jwh-j265-xrf8)

  ## [1.19.0] - 2027-01-02

  ### Upgrade notes

  - **Read this.**

  ### Added

  - **A feature.**

  ## [1.18.3] - 2026-12-30

  ### Fixed

  - **A bug.**
  """

  defp build(tag, declarations \\ %{}, opts \\ []) do
    Manifest.build(
      tag,
      Keyword.merge(
        [changelog: @changelog, declarations: declarations, released_at: @released_at],
        opts
      )
    )
  end

  defp errors(tag, declarations) do
    assert {:error, messages} = build(tag, declarations)
    Enum.join(messages, "\n")
  end

  describe "what the changelog decides" do
    test "a Security section makes the release a security fix, and its advisories are listed once" do
      assert {:ok, manifest} = build("v1.19.1")
      assert manifest["security"] == %{"fix" => true, "advisories" => ["GHSA-5jwh-j265-xrf8"]}
    end

    test "a release with no Security section is not one" do
      assert {:ok, manifest} = build("v1.18.3")
      assert manifest["security"] == %{"fix" => false, "advisories" => []}
    end

    test "a declaration overrides both" do
      declarations = %{"1.19.1" => %{security: false, advisories: []}}
      assert {:ok, manifest} = build("v1.19.1", declarations)
      assert manifest["security"] == %{"fix" => false, "advisories" => []}
    end

    test "a release the changelog does not have is refused" do
      assert errors("v1.18.9", %{}) =~ "CHANGELOG.md has no section for 1.18.9"
    end

    test "a release candidate reads the Unreleased section" do
      declarations = %{"1.20.0" => %{operator_action: ["from the final release's entry"]}}
      assert {:ok, manifest} = build("v1.20.0-rc.1", declarations)
      assert manifest["version"] == "1.20.0-rc.1"
      assert manifest["security"]["fix"] == false
      assert [%{"since" => "1.20.0"}] = manifest["operator_action"]
    end

    test "a candidate of a minor needs the minor's decision too" do
      assert errors("v1.20.0-rc.1", %{}) =~ "1.20.0 is a minor or major release"
    end
  end

  describe "the careful defaults" do
    test "a patch that declares nothing cannot be applied unattended or rolled back" do
      assert {:ok, manifest} = build("v1.19.1")
      refute Map.has_key?(manifest, "auto_apply")
      refute Map.has_key?(manifest, "rollback_to")
      assert manifest["operator_action"] == []
    end

    test "the fixed fields" do
      assert {:ok, manifest} = build("1.19.1")
      assert manifest["schema"] == 1
      assert manifest["version"] == "1.19.1"
      assert manifest["released_at"] == "2027-01-06T14:00:00Z"

      assert manifest["notes_url"] ==
               "https://github.com/The-Verscienta/kiln_cms/releases/tag/v1.19.1"

      assert {:ok, fork} = build("v1.19.1", %{}, repo: "someone/fork")
      assert fork["notes_url"] == "https://github.com/someone/fork/releases/tag/v1.19.1"
    end

    test "a minor release must have decided whether the operator has anything to do" do
      message = errors("v1.19.0", %{})
      assert message =~ "no :operator_action decision"
      assert message =~ ~s("1.19.0" => %{operator_action: [...]})

      # An entry that says other things is still not a decision.
      assert errors("v1.19.0", %{"1.19.0" => %{rollback_to: "~> 1.18.0"}}) =~
               "no :operator_action decision"

      assert {:ok, manifest} = build("v1.19.0", %{"1.19.0" => %{operator_action: []}})
      assert manifest["operator_action"] == []
    end

    test "a patch need not" do
      assert {:ok, _manifest} = build("v1.18.3", %{})
    end
  end

  describe "operator_action" do
    @declarations %{
      "1.17.0" => %{operator_action: ["too old to matter"]},
      "1.18.0" => %{operator_action: ["from the previous minor"]},
      "1.18.3" => %{operator_action: ["a patch of the previous minor", "and a second"]},
      "1.19.0" => %{operator_action: ["this minor"]},
      "1.19.1" => %{},
      "1.19.2" => %{operator_action: ["a later release"]}
    }

    test "is cumulative from the first release of the previous minor, oldest first" do
      assert {:ok, manifest} = build("v1.19.1", @declarations)

      assert manifest["operator_action"] == [
               %{"since" => "1.18.0", "summary" => "from the previous minor"},
               %{"since" => "1.18.3", "summary" => "a patch of the previous minor"},
               %{"since" => "1.18.3", "summary" => "and a second"},
               %{"since" => "1.19.0", "summary" => "this minor"}
             ]
    end

    test "a patch of the previous minor does not see the newer minor's" do
      assert {:ok, manifest} = build("v1.18.3", @declarations)
      sinces = Enum.map(manifest["operator_action"], & &1["since"])
      assert sinces == ["1.17.0", "1.18.0", "1.18.3", "1.18.3"]
    end
  end

  describe "rollback_to" do
    test "is carried as written" do
      declarations = %{"1.19.1" => %{rollback_to: ">= 1.19.0 and < 1.19.1"}}
      assert {:ok, manifest} = build("v1.19.1", declarations)
      assert manifest["rollback_to"] == ">= 1.19.0 and < 1.19.1"
    end

    test "must be a requirement, and must not include the release itself" do
      assert errors("v1.19.1", %{"1.19.1" => %{rollback_to: "anything older"}}) =~
               "is not a version requirement"

      assert errors("v1.19.1", %{"1.19.1" => %{rollback_to: "~> 1.19.0"}}) =~
               "includes 1.19.1 itself"
    end
  end

  describe "auto_apply" do
    test "true means every earlier patch of the minor, after the default delay" do
      assert {:ok, manifest} = build("v1.19.1", %{"1.19.1" => %{auto_apply: true}})

      assert manifest["auto_apply"] == %{
               "from" => ">= 1.19.0 and < 1.19.1",
               "not_before" => "2027-01-06T20:00:00Z"
             }

      assert Manifest.default_delay_hours() == 6
    end

    test "a release may narrow the range and shorten the delay" do
      declarations = %{
        "1.19.1" => %{auto_apply: %{from: "== 1.19.0", delay_hours: 0.5}}
      }

      assert {:ok, manifest} = build("v1.19.1", declarations)

      assert manifest["auto_apply"] == %{
               "from" => "== 1.19.0",
               "not_before" => "2027-01-06T14:30:00Z"
             }
    end

    test "false is the same as saying nothing" do
      assert {:ok, manifest} = build("v1.19.1", %{"1.19.1" => %{auto_apply: false}})
      refute Map.has_key?(manifest, "auto_apply")
    end

    test "is refused for a release that is not a security fix" do
      assert errors("v1.18.3", %{"1.18.3" => %{auto_apply: true}}) =~ "is not a security fix"
    end

    test "is refused for a minor release" do
      declarations = %{"1.19.0" => %{operator_action: [], auto_apply: true, security: true}}
      assert errors("v1.19.0", declarations) =~ "only a patch may declare :auto_apply"
    end

    test "is refused for a release candidate" do
      declarations = %{"1.20.1" => %{auto_apply: true, security: true}}
      assert errors("v1.20.1-rc.1", declarations) =~ "is a pre-release"
    end

    test "is refused when the same release asks something of the operator" do
      declarations = %{"1.19.1" => %{auto_apply: true, operator_action: ["do a thing"]}}
      assert errors("v1.19.1", declarations) =~ "cannot be applied unattended"
    end

    test "an earlier release's operator action does not block it" do
      declarations = %{
        "1.19.0" => %{operator_action: ["do a thing"]},
        "1.19.1" => %{auto_apply: true}
      }

      assert {:ok, manifest} = build("v1.19.1", declarations)
      assert manifest["auto_apply"]["from"] == ">= 1.19.0 and < 1.19.1"
    end

    test "a range that reaches the release itself is refused" do
      declarations = %{"1.19.1" => %{auto_apply: %{from: ">= 1.19.0"}}}
      assert errors("v1.19.1", declarations) =~ "includes 1.19.1 itself"
    end
  end

  describe "a declarations file with a mistake in it" do
    test "an unknown key is named, so a typo cannot silently drop a field" do
      assert errors("v1.19.1", %{"1.19.1" => %{rollback: "~> 1.19.0"}}) =~
               "unknown key :rollback"
    end

    test "every wrong shape is reported, whichever release is being built" do
      declarations = %{
        "v1.19.0" => %{},
        "1.19.2" => %{
          operator_action: "not a list",
          auto_apply: %{until: "x"},
          security: "yes",
          advisories: ["CVE-2027-1"],
          rollback_to: 1
        },
        "1.19.3" => %{operator_action: ["two\nlines"]},
        :"1.19.4" => %{}
      }

      message = errors("v1.19.1", declarations)

      assert message =~ ~s(declaration "v1.19.0": the key must be a final version)
      assert message =~ "declaration 1.19.2: :operator_action must be a list"
      assert message =~ "declaration 1.19.2: :auto_apply must be true, false, or"
      assert message =~ "declaration 1.19.2: :security must be true or false"
      assert message =~ "declaration 1.19.2: :advisories must be a list of GHSA identifiers"
      assert message =~ "declaration 1.19.2: :rollback_to must be a version requirement string"
      assert message =~ "declaration 1.19.3: :operator_action must be a list"
      assert message =~ "is not a version string to a map"
    end

    test "a tag that is not a release tag" do
      assert errors("latest", %{}) =~ "is not a release tag"
      assert errors("v1.19", %{}) =~ "is not a release tag"
      assert errors("v1.19.1+build", %{}) =~ "is not a release tag"
    end
  end

  describe "read_declarations/1" do
    @tag :tmp_dir
    test "reads literal data", %{tmp_dir: dir} do
      path = Path.join(dir, "release_manifest.exs")

      File.write!(path, """
      # a comment
      %{
        "1.19.1" => %{auto_apply: %{from: "== 1.19.0", delay_hours: 1}, operator_action: []},
        "1.19.0" => %{operator_action: ["one"], security: true}
      }
      """)

      assert {:ok, declarations} = Manifest.read_declarations(path)

      assert declarations == %{
               "1.19.1" => %{
                 auto_apply: %{from: "== 1.19.0", delay_hours: 1},
                 operator_action: []
               },
               "1.19.0" => %{operator_action: ["one"], security: true}
             }
    end

    @tag :tmp_dir
    test "runs nothing: a call in the file is refused, not evaluated", %{tmp_dir: dir} do
      path = Path.join(dir, "release_manifest.exs")
      marker = Path.join(dir, "ran")

      File.write!(path, """
      %{"1.19.1" => %{operator_action: [File.write!(#{inspect(marker)}, "x")]}}
      """)

      assert {:error, message} = Manifest.read_declarations(path)
      assert message =~ "may hold only literal"
      refute File.exists?(marker)
    end

    @tag :tmp_dir
    test "says what is wrong with a file that is missing, broken, or not a map", %{tmp_dir: dir} do
      assert {:error, missing} = Manifest.read_declarations(Path.join(dir, "nope.exs"))
      assert missing =~ "cannot read"

      broken = Path.join(dir, "broken.exs")
      File.write!(broken, "%{")
      assert {:error, message} = Manifest.read_declarations(broken)
      assert message =~ "broken.exs:"

      list = Path.join(dir, "list.exs")
      File.write!(list, "[]")
      assert {:error, message} = Manifest.read_declarations(list)
      assert message =~ "must hold a map"
    end

    test "the file in the tree reads, and builds a manifest for the current version" do
      assert {:ok, declarations} = Manifest.read_declarations(Manifest.declarations_path())
      assert is_map(declarations)

      # Every entry is well formed, whichever release is built next.
      changelog = File.read!("CHANGELOG.md")
      version = Mix.Project.config()[:version]

      case Manifest.build(version,
             changelog: changelog,
             declarations: declarations,
             released_at: @released_at
           ) do
        {:ok, manifest} ->
          assert manifest["version"] == version

        {:error, messages} ->
          # The only acceptable failures are ones the release author still has
          # to settle for THIS version; a malformed entry is never one.
          refute Enum.any?(messages, &(&1 =~ "declaration ")), Enum.join(messages, "\n")
      end
    end
  end

  test "encode!/1 writes JSON that reads back the same" do
    assert {:ok, manifest} = build("v1.19.1", %{"1.19.1" => %{auto_apply: true}})
    json = Manifest.encode!(manifest)
    assert String.ends_with?(json, "\n")
    assert Jason.decode!(json) == manifest
  end
end
