defmodule KilnCMS.CMS.EditorSave do
  @moduledoc """
  The content editor's Save for one document, for a screen that saves many: the
  SEO bulk editor (`KilnCMS.Seo.Bulk`) and a special date added from the content
  list (`KilnCMS.CMS.SpecialDates`).

  A draft (or any record that is not live) is written through its type's
  `:update`; a **published** one into its working copy (`:save_working_copy`'s
  `fields`), so nothing readers see changes until someone presses **Publish
  changes**. Both run as the actor, with the type's policies, field grants,
  validations and version history, and both refuse a row that changed after
  `record` was read.

  Core internals, not part of the overlay contract.
  """

  alias KilnCMS.CMS.ContentTypes

  @typedoc """
  Why a save was refused: the row changed since it was read, the actor may not
  change it, or the errors of what it failed on.
  """
  @type refusal :: :stale | :forbidden | [Exception.t()]

  @doc """
  Saves `changes` (held fields only, `KilnCMS.CMS.WorkingCopy`) on `record`, as
  just read for `actor`. The third element says where they went: `:held` in the
  working copy of a live document, `:saved` on the row itself.

  A membership that can't be read once the row is stored raises
  (`Changes.MaskHiddenFields`), as if nothing had been. `:on_stored` is called
  before that with the lock version stored and where the changes went.
  """
  @spec save(map(), struct(), map(), term(), keyword()) ::
          {:ok, struct(), :held | :saved} | {:error, refusal()}
  def save(descriptor, record, changes, actor, opts \\ [])

  def save(descriptor, %{state: :published} = record, changes, actor, opts) do
    descriptor
    |> ContentTypes.save_working_copy(noting(record, :held, opts), %{fields: changes},
      actor: actor,
      tenant: record.org_id
    )
    |> result(:held)
  end

  def save(descriptor, record, changes, actor, opts) do
    descriptor
    |> ContentTypes.update(noting(record, :saved, opts), changes,
      actor: actor,
      tenant: record.org_id,
      context: %{kiln_if_match: [{record.lock_version, to_string(record.state)}]}
    )
    |> result(:saved)
  end

  defp noting(record, how, opts) do
    case opts[:on_stored] do
      nil ->
        record

      tell ->
        # Ahead of the hook that reads the grants.
        record
        |> Ash.Changeset.new()
        |> Ash.Changeset.after_transaction(
          fn _changeset, result ->
            with {:ok, stored} <- result, do: tell.(stored.lock_version, how)
            result
          end,
          prepend?: true
        )
    end
  end

  defp result({:ok, record}, how), do: {:ok, record, how}

  defp result({:error, error}, _how) do
    errors = flatten(error)

    cond do
      Enum.any?(errors, &stale?/1) -> {:error, :stale}
      forbidden?(error) -> {:error, :forbidden}
      true -> {:error, errors}
    end
  end

  @doc "Whether `error` is a policy's refusal."
  @spec forbidden?(term()) :: boolean()
  def forbidden?(error) do
    match?(%Ash.Error.Forbidden{}, error) or
      Enum.any?(flatten(error), &match?(%Ash.Error.Forbidden.Policy{}, &1))
  end

  defp stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale?(%KilnCMS.CMS.Errors.PreconditionFailed{}), do: true
  defp stale?(_error), do: false

  defp flatten(%{errors: errors}) when is_list(errors), do: Enum.flat_map(errors, &flatten/1)
  defp flatten(error), do: [error]
end
