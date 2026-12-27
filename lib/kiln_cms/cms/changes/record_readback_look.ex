defmodule KilnCMS.CMS.Changes.RecordReadbackLook do
  @moduledoc """
  Writes one look onto a read-back check (#3951): appends the observation,
  moves the state, and settles the check when the page was right or this was
  the last look.

  A compare-and-swap (ADR 0074) on the look count the caller read: a check that
  was superseded, or looked at by another job, since then is a `StaleRecord`.
  """
  use Ash.Resource.Change

  require Ash.Expr

  alias KilnCMS.Readback.Judge

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_argument(changeset, :observation) do
      nil -> changeset
      observation -> record(changeset, changeset.data, observation)
    end
  end

  defp record(changeset, check, observation) do
    looks = check.looks
    verified? = observation.state == :verified
    settled? = verified? or Ash.Changeset.get_argument(changeset, :final)

    changeset
    |> Ash.Changeset.filter(Ash.Expr.expr(is_nil(settled_at) and looks == ^looks))
    |> Ash.Changeset.force_change_attributes(%{
      state: observation.state,
      looks: looks + 1,
      observations: (check.observations || []) ++ [observation],
      seen_revision: newest(check.seen_revision, observation.seen_revision),
      last_evidence:
        Judge.evidence(check.kind, observation, observation.http_status) || check.last_evidence
    })
    |> force_if(observation.state == :stale, :last_stale_at, observation.at)
    |> force_if(verified?, :verified_at, observation.at)
    |> force_if(settled?, :settled_at, DateTime.utc_now())
    |> force_if(settled?, :next_look_at, nil)
  end

  defp force_if(changeset, true, name, value),
    do: Ash.Changeset.force_change_attribute(changeset, name, value)

  defp force_if(changeset, false, _name, _value), do: changeset

  defp newest(nil, seen), do: seen
  defp newest(seen, nil), do: seen
  defp newest(a, b), do: if(Judge.newer?(b, a), do: b, else: a)
end
