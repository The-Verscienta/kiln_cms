defmodule KilnCMS.Forms.Retention do
  @moduledoc """
  How long a form's entries are kept (#2265), and when one will be deleted.

  A form keeps its entries for its own `KilnCMS.CMS.Form.retention_days`
  when that is set: `0` keeps them forever, a number of days deletes each
  entry that many days after it arrived. A form with no setting of its own
  uses its site's default, `KilnCMS.CMS.FormRetentionSettings`; a site with
  no default keeps entries forever.

  The deleting is `KilnCMS.CMS.FormSubmission`'s `:prune_expired`, which
  works out the cutoff itself from these rules, and
  `KilnCMS.Forms.RetentionWorker` runs it for every form of every site once a
  day. An entry is therefore deleted at the first run on or after the moment
  `deletes_at/2` names, not at that moment exactly.
  """

  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormRetentionSettings
  alias KilnCMS.SystemActor

  @doc "The system actor the retention prune runs as: `SystemActor.resolve(:form_retention)`."
  @spec system() :: SystemActor.t() | term()
  def system, do: SystemActor.resolve(:form_retention)

  @doc """
  The site default for `org_id`: `{:ok, days}`, `{:ok, nil}` (keep forever,
  or no row), or `:error` when it could not be read.

  Read as `system/0` with `authorize_with: :error`: a refused read would
  otherwise answer "no row", which means "keep forever" and looks fine.
  """
  @spec site_days(Ash.UUID.t() | nil) :: {:ok, pos_integer() | nil} | :error
  def site_days(org_id) do
    case CMS.list_form_retention_settings(
           actor: system(),
           authorize?: true,
           authorize_with: :error,
           tenant: org_id
         ) do
      {:ok, []} -> {:ok, nil}
      {:ok, [%FormRetentionSettings{retention_days: days}]} -> {:ok, days}
      _unreadable -> :error
    end
  end

  @doc """
  The days `form`'s entries are kept, given its site's default `site_days`:
  `nil` keeps them forever.
  """
  @spec effective_days(map(), pos_integer() | nil) :: pos_integer() | nil
  def effective_days(form, site_days) do
    case Map.get(form, :retention_days) do
      0 -> nil
      days when is_integer(days) and days > 0 -> days
      _site_default -> site_days
    end
  end

  @doc """
  When an entry that arrived at `inserted_at` becomes due for deletion under
  a retention of `days`, or `nil` when it is kept forever.
  """
  @spec deletes_at(DateTime.t() | NaiveDateTime.t(), pos_integer() | nil) ::
          DateTime.t() | nil
  def deletes_at(_inserted_at, nil), do: nil

  def deletes_at(%NaiveDateTime{} = inserted_at, days),
    do: inserted_at |> DateTime.from_naive!("Etc/UTC") |> deletes_at(days)

  def deletes_at(%DateTime{} = inserted_at, days) when is_integer(days) and days > 0,
    do: DateTime.add(inserted_at, days, :day)
end
