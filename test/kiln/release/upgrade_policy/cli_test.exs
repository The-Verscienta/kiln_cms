defmodule Kiln.Release.UpgradePolicy.CLITest do
  @moduledoc """
  The command line of the upgrade policy (ADR 0121): its exit codes, and
  that standard output is one JSON object whatever came in. The updater's
  script reads nothing else.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureIO
  import Kiln.Release.Fixtures

  alias Kiln.Release.UpgradePolicy.CLI

  @patch %{"1.19.1" => %{auto_apply: true, rollback_to: ">= 1.19.0 and < 1.19.1"}}
  @selftest Path.expand("../../../../rel/overlays/share/upgrade-policy/selftest.json", __DIR__)

  defp input(overrides \\ %{}),
    do: decide_input(attested("1.19.0"), attested("1.19.1", @patch, security: true), overrides)

  # Runs a command and returns `{exit_code, object}`, having checked that the
  # output is exactly one JSON object on one line.
  defp run(args, input) do
    input = if is_binary(input), do: input, else: Jason.encode!(input)
    assert {code, output} = CLI.run(args, input)
    assert String.ends_with?(output, "\n")
    assert [line] = String.split(output, "\n", trim: true)
    assert {:ok, %{"version" => 1, "policy_level" => 1} = object} = Jason.decode(line)
    {code, object}
  end

  describe "decide" do
    test "apply is exit 0, and the only exit 0" do
      assert {0, %{"decision" => "apply", "reason" => nil}} = run(["decide"], input())
    end

    test "refuse is exit 3" do
      assert {3, %{"decision" => "refuse", "reason" => "target_mismatch"}} =
               run(["decide"], input(%{"target_version" => "1.19.2"}))
    end

    test "wait is exit 4" do
      waiting = input(%{"trigger" => "automatic", "now" => "2027-01-06T15:00:00Z"})

      assert {4, %{"decision" => "wait", "retry_at" => "2027-01-06T20:00:00Z"}} =
               run(["decide"], waiting)
    end

    test "the input the image build runs is applied" do
      assert {0, %{"decision" => "apply", "from_version" => "1.19.0", "to_version" => "1.19.1"}} =
               run(["decide"], File.read!(@selftest))
    end
  end

  describe "reach" do
    setup do
      %{
        input: %{
          "version" => 1,
          "settings" => %{"repository" => repository()},
          "running" => %{"attestations" => [attested("1.19.0")]},
          "candidates" => ["1.19.1", "1.20.0", "1.21.0"]
        }
      }
    end

    test "an answer is exit 0", ctx do
      assert {0, %{"patch" => "1.19.1", "minor" => "1.20.0", "beyond" => "1.21.0"}} =
               run(["reach"], ctx.input)
    end

    test "a running image that is not a signed release is exit 3", ctx do
      assert {3, %{"reason" => "running_not_signed", "running_version" => nil}} =
               run(["reach"], put_in(ctx.input, ["running", "attestations"], []))
    end
  end

  describe "input that cannot be used is exit 2, with an error object" do
    test "text that is not JSON" do
      for text <- ["", "{", "not json", ~s({"version": 1} trailing), <<255, 254>>] do
        assert {2, %{"error" => "invalid_json", "detail" => _}} = run(["decide"], text)
        assert {2, %{"error" => "invalid_json"}} = run(["reach"], text)
      end
    end

    test "JSON that is not an object" do
      for text <- ["[]", "1", "null", ~s("decide")] do
        assert {2, %{"error" => "invalid_input"}} = run(["decide"], text)
      end
    end

    test "an input version this release does not know" do
      assert {2, %{"error" => "unsupported_version", "detail" => detail}} =
               run(["decide"], input(%{"version" => 2}))

      assert detail == "input version 2 is not 1"
    end

    test "a missing required key" do
      assert {2, %{"error" => "invalid_input", "detail" => "now is missing"}} =
               run(["decide"], Map.delete(input(), "now"))
    end

    test "more input than the limit, whatever it holds" do
      most = CLI.max_input_bytes()
      padded = fn bytes -> String.pad_trailing(Jason.encode!(input()), bytes) end

      # Trailing blanks are still one JSON value: at the limit it is read.
      assert {0, %{"decision" => "apply"}} = run(["decide"], padded.(most))

      for command <- ["decide", "reach"] do
        assert {2, %{"error" => "input_too_large", "detail" => detail}} =
                 run([command], padded.(most + 1))

        assert detail == "standard input is larger than #{most} bytes"
      end
    end

    test "a list longer than the policy reads" do
      %{attestations: most} = Kiln.Release.UpgradePolicy.limits()
      junk = List.duplicate(%{}, most + 1)

      assert {2, %{"error" => "invalid_input", "detail" => detail}} =
               run(["decide"], put_in(input(), ["candidate", "withdrawals"], junk))

      assert detail == "candidate.withdrawals holds more than #{most} entries"
    end

    test "an unknown command, none, or more than one" do
      for args <- [[], ["verify"], ["decide", "reach"], ["--help"], ["Decide"]] do
        assert {2, %{"error" => "unknown_command"}} = run(args, input())
      end
    end
  end

  describe "a crash" do
    # Nothing a command reads makes `run/2` crash, so the boundary `main/0`
    # puts around it is called with something that does.
    defp crashed(fun) do
      {result, stderr} = with_io(:stderr, fn -> CLI.attempt(fun) end)
      assert {70, output} = result
      assert [line] = String.split(output, "\n", trim: true)

      assert Jason.decode!(line) == %{
               "version" => 1,
               "policy_level" => 1,
               "error" => "crash",
               "detail" => "the policy command crashed; see standard error"
             }

      stderr
    end

    test "is exit 70 with the crash object, and the reason on standard error only" do
      assert crashed(fn -> raise "the secret reason" end) =~
               "upgrade-policy crashed: ** (RuntimeError) the secret reason"

      assert crashed(fn -> throw(:thrown) end) =~ "upgrade-policy crashed: ** (throw) :thrown"
      assert crashed(fn -> exit(:gone) end) =~ "upgrade-policy crashed: ** (exit) :gone"
      assert crashed(fn -> :erlang.error(:badarg) end) =~ "(ArgumentError)"
    end

    test "an answer passes through untouched" do
      assert CLI.attempt(fn -> {3, "{}\n"} end) == {3, "{}\n"}
      assert CLI.attempt(fn -> CLI.run(["decide"], "{") end) == CLI.run(["decide"], "{")
    end
  end

  property "whatever comes in, one JSON object goes out and nothing is applied" do
    check all(
            text <- one_of([binary(max_length: 64), string(:printable, max_length: 64)]),
            command <- member_of(["decide", "reach"])
          ) do
      assert {2, %{"error" => _}} = run([command], text)
    end
  end
end
