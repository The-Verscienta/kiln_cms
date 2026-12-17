defmodule KilnCMS.Backups.JobStepTest do
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.{JobStep, Lock}

  @steps Enum.map(Lock.steps(), &Atom.to_string/1)

  test "a plaintext run's names are the steps; an encrypted run's are sealed" do
    for step <- @steps do
      assert JobStep.name(step, false) == step
      assert JobStep.name(step, true) == "sealed:" <> step
      assert JobStep.base(JobStep.name(step, true)) == step
      assert JobStep.base(step) == step
      assert JobStep.sealed?(JobStep.name(step, true))
      refute JobStep.sealed?(step)
    end
  end

  test "this release knows every step, plain or sealed once; no sealed name is a step" do
    for step <- @steps do
      assert JobStep.known?(step)
      assert JobStep.known?(JobStep.name(step, true))
      refute JobStep.name(step, true) in @steps
    end

    refute JobStep.known?("sealed:sealed:dump")
    refute JobStep.known?("sealed:delete")
    refute JobStep.known?("delete")
    refute JobStep.known?(nil)
    refute JobStep.known?(7)
  end
end
