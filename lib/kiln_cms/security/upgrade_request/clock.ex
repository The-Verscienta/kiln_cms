defmodule KilnCMS.Security.UpgradeRequest.Clock do
  @moduledoc """
  The database's clock, for judging a `KilnCMS.Security.UpgradeRequest`'s
  expiry in a write. Every node asks the same clock, so nodes whose own
  clocks differ agree on whether a request is still open.

  It is `clock_timestamp()`, the time the question is asked, and not `now()`,
  which inside a transaction is the time the transaction began. A write
  asks after it holds the row's lock, so a write that waited for the lock
  judges the row at the moment it got it, not at the moment it started
  waiting.

  The `:open` and `:timed_out` reads compare `expires_at` with `now()` in
  their filter. A read is one statement, so its `now()` is when it ran. A
  write that follows a read asks this clock later, so a row the sweep read
  as out of time is still out of time when `:expire` judges it.
  """

  alias KilnCMS.Repo

  @doc "The database's `clock_timestamp()`, in UTC."
  @spec now() :: DateTime.t()
  def now do
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp()")
    now
  end
end
