defmodule KilnCMS.CMS.Errors.WriteConflict do
  @moduledoc """
  A write over JSON:API, GraphQL or MCP that lost a race to another write: the
  record changed after the request read it, and it is still there for this
  caller to read (`KilnCMS.CMS.Changes.ReportWriteConflict`, #4030, #4070).
  Nothing was written.

  It carries the version and state the record has now, so a client can tell
  what it lost to before it reads the record again.

  Not `KilnCMS.CMS.Errors.PreconditionFailed`, which is the client's own
  `If-Match` or `expected_lock_version` failing, and not
  `Ash.Error.Changes.StaleRecord`, which is what every other caller of the same
  actions gets and matches on.
  """
  use Splode.Error, fields: [:lock_version, :state], class: :invalid

  @impl true
  def message(_error) do
    "This content was changed by someone else while the request was running, " <>
      "so nothing was written. Read it again and retry."
  end
end
