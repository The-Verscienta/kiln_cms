defmodule KilnCMS.CMS.BulkPublishChanges do
  @moduledoc """
  The unpublished changes (the working copy, `KilnCMS.CMS.WorkingCopy`) of many
  live records put on the site in one run, for the content list's **Publish
  changes**.

  Two steps, because a person confirms in between: `plan/2` reads each record
  and notes the version that was confirmed, and `run/2` publishes exactly that
  version. A record saved by anyone after the plan is refused (`:stale`), so
  nothing goes live that was not there when the run was confirmed.

  Each record goes through its type's own `:publish_changes` as the actor, so
  policies, validations, version history and the optimistic lock are those of
  the editor's **Publish changes**. What the editor would ask about, this run
  cannot, so it refuses the record and the person opens it:

    * a change to a safety field, which needs a severity
      (`KilnCMS.CMS.Severity`);
    * a type the site asks a change note for (`KilnCMS.CMS.ChangeNotes`);
    * a field also changed on the live page since (`WorkingCopy.reconcile/1`).

  ## Who may

  The people who may **Publish** on the site (`may_publish?/2`): admins, and
  editors where the site lets them. That is narrower than `:publish_changes`
  itself, which every editor may run on a record they have open. It is asked
  again when the run starts, not only when the button was drawn.

  Core internals, not part of the overlay contract.
  """

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.EditorialSettings
  alias KilnCMS.CMS.EditorSave
  alias KilnCMS.CMS.WorkingCopy

  require Logger

  @typedoc """
  One ticked record. `version` is the `lock_version` the person confirmed, or
  nil when there was nothing to publish; `status` is set when the record could
  not be read.
  """
  @type item :: %{
          kind: String.t(),
          id: String.t(),
          title: String.t() | nil,
          version: integer() | nil,
          status: :pending | :skipped | :gone | :unreadable
        }

  @typedoc """
  Why a record was refused: see the moduledoc, or the action's own error.
  """
  @type reason :: :stale | :severity | :change_note | :conflict | :unreadable | Exception.t()

  @typedoc "`:skipped` had nothing to publish."
  @type result :: %{
          kind: String.t(),
          id: String.t(),
          title: String.t() | nil,
          status: :published | :skipped | :refused | :gone,
          reason: reason() | nil
        }

  @doc "Whether `actor` may publish many records' changes at once on `org`."
  @spec may_publish?(map() | nil, struct() | String.t() | nil) :: boolean()
  def may_publish?(actor, org) do
    case Scoping.effective_tier(actor, org) do
      :admin -> true
      :editor -> EditorialSettings.editors_can_publish?(Scoping.subject_org_id(org))
      _other -> false
    end
  end

  @doc "Reads each `{kind, id}` for `:actor` on `:tenant`, in the order given."
  @spec plan([{String.t(), String.t()}], keyword()) :: [item()]
  def plan(keys, opts), do: Enum.map(keys, fn {kind, id} -> plan_item(kind, id, opts) end)

  defp plan_item(kind, id, opts) do
    item = %{kind: kind, id: id, title: nil, version: nil, status: :skipped}

    case read(kind, id, opts) do
      {:ok, record} ->
        if WorkingCopy.pending?(record),
          do: %{item | title: record.title, version: record.lock_version, status: :pending},
          else: %{item | title: record.title}

      {:error, status} ->
        %{item | status: status}
    end
  end

  @doc """
  Publishes the planned `items` as `:actor` on `:tenant`, each on its own: one
  refusal stops none of the others. `{:error, :forbidden}`, with nothing
  written, when the actor may not (`may_publish?/2`).
  """
  @spec run([item()], keyword()) :: {:ok, [result()]} | {:error, :forbidden}
  def run(items, opts) do
    if may_publish?(Keyword.fetch!(opts, :actor), Keyword.fetch!(opts, :tenant)),
      do: {:ok, Enum.map(items, &publish(&1, opts))},
      else: {:error, :forbidden}
  end

  defp publish(%{status: :pending} = item, opts) do
    case read(item.kind, item.id, opts) do
      {:ok, record} -> publish_record(record, item, opts)
      {:error, status} -> unread(item, status)
    end
  rescue
    # A read failed part-way: said of this record, and the run goes on and
    # reports what it did.
    error ->
      if failed_read?(error),
        do: settle(item, error, opts),
        else: reraise(error, __STACKTRACE__)
  end

  defp publish(%{status: :skipped} = item, _opts), do: result(item, :skipped)
  defp publish(%{status: status} = item, _opts), do: unread(item, status)

  defp publish_record(record, item, opts) do
    cond do
      # Someone else published or discarded them in the meantime.
      not WorkingCopy.pending?(record) ->
        result(item, :skipped)

      record.lock_version != item.version ->
        result(item, :refused, :stale)

      WorkingCopy.reconcile(record).conflicts != [] ->
        result(item, :refused, :conflict)

      true ->
        item.kind
        |> ContentTypes.transition("publish_changes", record,
          actor: Keyword.fetch!(opts, :actor),
          tenant: Keyword.fetch!(opts, :tenant),
          context: %{require_change_severity: true, require_change_note: true}
        )
        |> published(item, opts)
    end
  end

  defp published({:ok, _record}, item, _opts), do: result(item, :published)

  defp published({:error, error}, item, opts) do
    if failed_read?(error),
      do: settle(item, error, opts),
      else: result(item, :refused, reason(error))
  end

  # A write can be stored before a read after it fails (`Changes.MaskHiddenFields`),
  # so the row is asked: a newer version with nothing pending is this run's.
  defp settle(item, error, opts) do
    Logger.warning(
      "Bulk publish of #{item.kind} #{item.id} met a failed read: #{Exception.message(error)}"
    )

    if stored?(item, opts),
      do: result(item, :published),
      else: result(item, :refused, :unreadable)
  end

  defp stored?(item, opts) do
    # authorize?: false — the actor's membership may be what can't be read. Only
    # the version of a record they have just read is looked at, and nothing of it
    # is shown.
    opts = [tenant: Keyword.fetch!(opts, :tenant), authorize?: false]

    case read(item.kind, item.id, opts) do
      {:ok, record} -> not WorkingCopy.pending?(record) and record.lock_version > item.version
      {:error, _status} -> false
    end
  end

  defp reason(error) do
    errors = EditorSave.flatten(error)

    cond do
      EditorSave.forbidden?(error) -> error
      Enum.any?(errors, &EditorSave.stale?/1) -> :stale
      on_field?(errors, :change_severity) -> :severity
      on_field?(errors, :change_note) -> :change_note
      true -> error
    end
  end

  defp on_field?(errors, field), do: Enum.any?(errors, &(Map.get(&1, :field) == field))

  defp unread(item, :gone), do: result(item, :gone)
  defp unread(item, :unreadable), do: result(item, :refused, :unreadable)

  defp result(item, status, reason \\ nil) do
    item |> Map.take([:kind, :id, :title]) |> Map.merge(%{status: status, reason: reason})
  end

  defp failed_read?(%Ash.Error.Unknown{}), do: true
  defp failed_read?(error), do: Scoping.lookup_error?(error)

  # An id that is not one, a removed type and a record the actor may not read
  # are as gone as a deleted one. A read that failed says nothing about it.
  defp read(kind, id, opts) do
    case ContentTypes.get_record(kind, id, Keyword.take(opts, [:actor, :tenant, :authorize?])) do
      {:ok, record} ->
        {:ok, record}

      {:error, :unknown_content_type} ->
        {:error, :gone}

      {:error, %struct{} = error} when struct in [Ash.Error.Invalid, Ash.Error.Forbidden] ->
        Scoping.raise_unreadable(error)
        {:error, :gone}

      {:error, _error} ->
        {:error, :unreadable}
    end
  rescue
    error ->
      if failed_read?(error),
        do: {:error, :unreadable},
        else: reraise(error, __STACKTRACE__)
  end
end
