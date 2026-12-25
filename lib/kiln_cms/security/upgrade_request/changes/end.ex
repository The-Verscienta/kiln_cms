defmodule KilnCMS.Security.UpgradeRequest.Changes.End do
  @moduledoc """
  The guard of the transitions that end a `KilnCMS.Security.UpgradeRequest`
  (`to:` `:cancelled`, `:expired` or `:closed`), judged on the row **as
  locked** (a `before_action`, declared after `get_and_lock_for_update()`)
  and on the database's clock:

    * `:cancelled`: from an open pending request only. A claimed one is
      refused (`:claimed`): the updater may already be swapping the image.
    * `:expired`: from a pending or claimed request whose time ran out, and
      from no other.
    * `:expired` with `release?: true`: from a claimed request whose
      `claimed_by_credential_id` is the action's `credential_id` argument,
      its time run out or not. That credential was revoked, so nothing may
      act on its claim any more (`:release`). The changeset's context says
      so (`:upgrade_request_released?`), for the event.
    * `:closed`: from an open pending request, or from an open claimed one
      whose `claimed_by_credential_id` is the action's `credential_id`
      argument. Another credential is refused (`:claimed_by_another`), and
      `closed_at` is stamped.

  Anything else is refused with
  `KilnCMS.Security.Errors.UpgradeRequestRefused` (`:not_open`) and nothing
  is written. The state it left is put in the changeset's context
  (`:upgrade_request_was`) for the event.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.Errors.UpgradeRequestRefused
  alias KilnCMS.Security.UpgradeRequest
  alias KilnCMS.Security.UpgradeRequest.Clock

  @impl true
  def init(opts) do
    case Keyword.get(opts, :to) do
      to when to in [:cancelled, :expired, :closed] -> {:ok, opts}
      other -> {:error, "to: must be :cancelled, :expired or :closed, got: #{inspect(other)}"}
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    to = Keyword.fetch!(opts, :to)
    release? = Keyword.get(opts, :release?, false) == true
    how = if release?, do: :released, else: to

    Ash.Changeset.before_action(changeset, fn %{data: request} = changeset ->
      now = Clock.now()

      case judge(how, request, changeset, now) do
        :ok ->
          changeset
          |> Ash.Changeset.set_context(%{
            upgrade_request_was: Atom.to_string(request.state),
            upgrade_request_released?: release?
          })
          |> Ash.Changeset.force_change_attribute(:state, to)
          |> stamp(to, now)

        {:refuse, reason} ->
          Ash.Changeset.add_error(changeset, UpgradeRequestRefused.exception(reason: reason))
      end
    end)
  end

  defp judge(:cancelled, request, _changeset, now) do
    cond do
      not UpgradeRequest.open?(request, now) -> {:refuse, :not_open}
      request.state == :pending -> :ok
      true -> {:refuse, :claimed}
    end
  end

  defp judge(:expired, request, _changeset, now) do
    if UpgradeRequest.timed_out?(request, now), do: :ok, else: {:refuse, :not_open}
  end

  # Whatever its time: the claim's holder is gone.
  defp judge(:released, request, changeset, _now) do
    credential_id = Ash.Changeset.get_argument(changeset, :credential_id)

    if request.state == :claimed and is_binary(credential_id) and
         request.claimed_by_credential_id == credential_id,
       do: :ok,
       else: {:refuse, :not_open}
  end

  defp judge(:closed, request, changeset, now) do
    credential_id = Ash.Changeset.get_argument(changeset, :credential_id)

    cond do
      UpgradeRequest.closable_by?(request, credential_id, now) -> :ok
      UpgradeRequest.open?(request, now) -> {:refuse, :claimed_by_another}
      true -> {:refuse, :not_open}
    end
  end

  defp stamp(changeset, :closed, now),
    do: Ash.Changeset.force_change_attribute(changeset, :closed_at, now)

  defp stamp(changeset, _to, _now), do: changeset
end
