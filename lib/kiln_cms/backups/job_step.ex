defmodule KilnCMS.Backups.JobStep do
  @moduledoc """
  The step name a `KilnCMS.Backups.StepWorker` job carries in `args["step"]`
  (#3824).

  A step of an **encrypted** run, every one after its start, is enqueued as
  `"sealed:<step>"` (`"sealed:dump"`, `"sealed:archive"`, …); a plaintext
  run's steps keep their plain names. The `sealed:` form is for releases from
  before #3824: none of them knows it, so the unknown-step guard they have
  had since #2225 (`StepWorker`) makes one that fetches it snooze, fail the
  attempt and then cancel it, with nothing written, instead of running the
  step in plaintext beside the run's `.age` files. A release from before
  #2225 finds the job is not the step its lock row names and cancels it as
  superseded, which writes nothing either.

  Only the job's name changes. The lock row (`KilnCMS.Backups.Lock`) keeps the
  base step, a value of `Lock.steps/0`, which every release reads: this
  release maps the job's name back with `base/1` wherever it compares it
  with the row or dispatches on it.

  A prefix rather than a suffix or a new word: it can never collide with a
  step (none holds a `:`), it reads as the step it is in Oban's tables, and
  `base/1` is one match.

  The run's choice is recorded in its `state.json`
  (`KilnCMS.Backups.WorkState.encryption/1`); `KilnCMS.Backups.Steps` refuses
  a step whose job name disagrees with it.
  """

  alias KilnCMS.Backups.Lock

  @prefix "sealed:"

  @doc """
  The job name of `step` (a step's plain name) for a run that is `sealed?`
  (encrypted) or not.
  """
  @spec name(String.t(), boolean()) :: String.t()
  def name(step, true) when is_binary(step), do: @prefix <> step
  def name(step, false) when is_binary(step), do: step

  @doc ~s(The step a job name stands for: `"sealed:dump"` is `"dump"`.)
  @spec base(term()) :: term()
  def base(@prefix <> step), do: step
  def base(name), do: name

  @doc "Whether a job name is a sealed step's."
  @spec sealed?(term()) :: boolean()
  def sealed?(@prefix <> _step), do: true
  def sealed?(_name), do: false

  @doc """
  Whether this release knows the step a job name stands for: a value of
  `Lock.steps/0`, plain or sealed once.
  """
  @spec known?(term()) :: boolean()
  def known?(name) do
    step = base(name)
    is_binary(step) and step in Enum.map(Lock.steps(), &Atom.to_string/1)
  end
end
