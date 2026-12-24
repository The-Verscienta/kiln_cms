defmodule KilnCMS.AntiVirus.Gate do
  @moduledoc """
  Bounds how many malware scans run at once on this node (part of #2263).

  A scan holds a connection to `clamd` and one of its threads for up to
  `CLAMAV_TIMEOUT_MS`, and the uploads it is for come from anonymous visitors.
  This is a second instance of `KilnCMS.Media.TransformGate`, with its own
  slots and queue, so scans and image renders never wait for each other. That
  gate monitors its callers: a request killed mid-scan frees its slot.
  """

  alias KilnCMS.Media.TransformGate

  # `clamd` runs 10 threads by default (`MaxThreads`), shared by every node.
  @slots 4
  @max_queue 16

  @doc false
  def child_spec(opts) do
    opts = Keyword.merge([name: __MODULE__, slots: @slots, max_queue: @max_queue], opts)
    %{id: opts[:name], start: {TransformGate, :start_link, [opts]}}
  end

  @doc """
  Runs `fun` holding a slot, or answers `{:error, :busy}` when none came free
  within `:timeout` milliseconds or the queue is full.
  """
  @spec run((-> result), keyword()) :: result | {:error, :busy} when result: term()
  def run(fun, opts), do: TransformGate.run(fun, Keyword.put_new(opts, :server, __MODULE__))
end
