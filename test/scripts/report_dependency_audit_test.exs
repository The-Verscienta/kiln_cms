defmodule KilnCMS.Scripts.ReportDependencyAuditTest do
  @moduledoc """
  `scripts/ci/report_dependency_audit.sh` keeps one issue about the nightly
  dependency audit (#3908), against a stubbed `gh` that records each call and
  the body it was given.
  """
  use ExUnit.Case, async: true

  @moduletag :shell_portability
  @moduletag :tmp_dir

  @script Path.expand("../../scripts/ci/report_dependency_audit.sh", __DIR__)

  # Lists the issues in $STUB_ISSUES through the script's own `--jq` filter,
  # serves $STUB_BODY as the open issue's text, and saves every body sent.
  @gh ~S"""
  #!/usr/bin/env bash
  method=GET url="" jq=""
  args=("$@")
  for ((i = 1; i < $#; i++)); do
    case "${args[$i]}" in
      -X) method="${args[$((i + 1))]}" ;;
      --jq) jq="${args[$((i + 1))]}" ;;
      repos/*) url="${args[$i]}" ;;
      body=@*) cp "${args[$i]#body=@}" "$STUB_DIR/$(echo "$method-$url" | tr '/' '_').md" ;;
      state=*) echo "${args[$i]}" >>"$STUB_DIR/calls" ;;
    esac
  done
  echo "$method $url" >>"$STUB_DIR/calls"
  case "$method $url" in
    "GET "*\?*) printf '%s' "$STUB_ISSUES" | jq -r "$jq" ;;
    "GET "*) cat "$STUB_BODY" ;;
    "POST "*/issues) echo "Opened #9." ;;
  esac
  """

  setup %{tmp_dir: tmp} do
    bin = Path.join(tmp, "bin")
    findings = Path.join(tmp, "findings")
    File.mkdir_p!(bin)
    File.mkdir_p!(findings)
    File.write!(Path.join(bin, "gh"), @gh)
    File.chmod!(Path.join(bin, "gh"), 0o755)
    %{bin: bin, findings: findings}
  end

  defp issue(number, attrs \\ %{}) do
    Map.merge(
      %{
        number: number,
        title: "Nightly dependency audit is failing",
        user: %{login: "github-actions[bot]"}
      },
      attrs
    )
  end

  defp report(ctx, result, issues, old_body \\ "") do
    File.rm(Path.join(ctx.tmp_dir, "calls"))
    old = Path.join(ctx.tmp_dir, "old.md")
    File.write!(old, old_body)

    {out, status} =
      System.cmd("bash", [@script, result, ctx.findings],
        stderr_to_stdout: true,
        env: [
          {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
          {"GH_REPO", "o/r"},
          {"RUN_URL", "https://example.test/run/1"},
          {"STUB_DIR", ctx.tmp_dir},
          {"STUB_ISSUES", Jason.encode!(issues)},
          {"STUB_BODY", old}
        ]
      )

    calls = ctx.tmp_dir |> Path.join("calls") |> File.read!() |> String.split("\n", trim: true)
    # The first call is always the list.
    assert ["GET repos/o/r/issues?state=open&labels=dependencies&per_page=100" | writes] = calls
    {out, status, writes}
  end

  defp finding(ctx, text) do
    File.write!(Path.join(ctx.findings, "findings.txt"), text)
    File.write!(Path.join(ctx.findings, "report.txt"), "== " <> text)
  end

  defp body(ctx, name), do: File.read!(Path.join(ctx.tmp_dir, name))

  test "a red audit opens an issue when none is open", ctx do
    finding(ctx, ".: mix hex.audit (plug 1.20.5)\n")

    assert {"Opened #9.\n", 0, ["POST repos/o/r/issues"]} = report(ctx, "failure", [])

    body = body(ctx, "POST-repos_o_r_issues.md")
    assert body =~ "<!-- audit-findings: "
    assert body =~ "```text\n.: mix hex.audit (plug 1.20.5)\n"
    assert body =~ "https://example.test/run/1"
  end

  test "only its own issue counts: not a look-alike, a pull request or another title", ctx do
    finding(ctx, "x\n")

    others = [
      issue(3, %{user: %{login: "someone"}}),
      issue(4, %{pull_request: %{url: "x"}}),
      issue(5, %{title: "Nightly dependency audit is failing again"})
    ]

    assert {_, 0, ["POST repos/o/r/issues"]} = report(ctx, "failure", others)
    assert {_, 0, []} = report(ctx, "success", others)
  end

  test "the same findings update the text without a comment", ctx do
    finding(ctx, ".: mix hex.audit (plug 1.20.5)\n")
    assert {_, 0, _} = report(ctx, "failure", [])
    old = body(ctx, "POST-repos_o_r_issues.md")

    assert {out, 0, ["GET repos/o/r/issues/7", "PATCH repos/o/r/issues/7"]} =
             report(ctx, "failure", [issue(8), issue(7)], old)

    assert out =~ "the findings are the same"
  end

  test "changed findings update the text and comment", ctx do
    finding(ctx, ".: mix hex.audit (plug 1.20.5)\n")
    assert {_, 0, _} = report(ctx, "failure", [])
    old = body(ctx, "POST-repos_o_r_issues.md")
    finding(ctx, ".: mix hex.audit (mint 1.0.0, plug 1.20.5)\n")

    assert {_, 0,
            [
              "GET repos/o/r/issues/7",
              "PATCH repos/o/r/issues/7",
              "POST repos/o/r/issues/7/comments"
            ]} = report(ctx, "failure", [issue(7)], old)

    assert body(ctx, "POST-repos_o_r_issues_7_comments.md") =~ "mint 1.0.0"
  end

  test "a green audit comments and closes the issue, and does nothing without one", ctx do
    assert {_, 0, writes} = report(ctx, "success", [issue(7)])

    assert writes == [
             "POST repos/o/r/issues/7/comments",
             "state=closed",
             "PATCH repos/o/r/issues/7"
           ]

    assert {_, 0, []} = report(ctx, "success", [])
  end

  test "an audit that died without a result is reported, not taken for green", ctx do
    for result <- ["failure", "cancelled", "skipped"] do
      assert {_, 0, ["POST repos/o/r/issues"]} = report(ctx, result, [])
      assert body(ctx, "POST-repos_o_r_issues.md") =~ "ended as \"#{result}\" without a result"
    end
  end

  test "advisory text stays inside the code block and never reaches the shell", ctx do
    pwned = Path.join(ctx.tmp_dir, "pwned")

    finding(ctx, """
    \e[31mred\e[0m
    ```
    @someone </details> $(touch #{pwned}) `touch #{pwned}`
    """)

    assert {_, 0, _} = report(ctx, "failure", [])
    refute File.exists?(pwned)

    body = body(ctx, "POST-repos_o_r_issues.md")
    # Two blocks, each opened and closed once.
    assert length(Regex.scan(~r/^```/m, body)) == 4
    assert body =~ "\nred\n'''\n@someone"
    refute body =~ "\e"
  end

  test "a huge report is cut to fit an issue", ctx do
    finding(ctx, String.duplicate("a line of output\n", 20_000))
    assert {_, 0, _} = report(ctx, "failure", [])
    assert byte_size(body(ctx, "POST-repos_o_r_issues.md")) < 65_536
  end
end
