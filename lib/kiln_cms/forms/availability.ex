defmodule KilnCMS.Forms.Availability do
  @moduledoc """
  Whether a form takes submissions right now, and what a visitor reads when
  it doesn't (#2264).

  A form is closed when it is inactive, before its `opens_at`, from its
  `closes_at` on, or once it holds `max_entries` stored entries. The first
  three are read from the form alone, by `status/2`, a pure function of the
  form and the clock: the public page, a form block, the embed and the schema
  decide it at render time from the form they hold, which may come from the
  page cache, so a page cached before the form opened shows it open when it
  is served after.

  "Full" is never decided here. Counting entries is a read of visitor data
  that a cached page cannot repeat, so a full form keeps rendering its fields
  until a submission is refused, and only the submission decides it, under a
  lock (`KilnCMS.CMS.Changes.EnforceFormEntryLimits`). The visitor then reads
  the same closed message.

  ## A form that needs a file it can't take (#2263)

  A form with a **required** file field is closed while it can't take files
  (`KilnCMS.Forms.Uploads.available_for?/1`: no malware scanner, no private
  storage, no tool to clean a PDF, or the form is not held to a human check a
  visitor can complete): `uploads_status/1`, reason
  `:uploads_off`. It is not part of `status/2`, which stays a function of the
  form and the clock and is asked about forms whose fields are not loaded.
  A page asks it when it renders, and a page from the cache may be out of
  date either way, so the submission asks again and is what decides.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Forms.Uploads

  @typedoc "Why a form is closed."
  @type reason :: :inactive | :not_open_yet | :ended | :full | :uploads_off

  @doc """
  `:open`, or `{:closed, reason}` from `form`'s `active` flag and schedule at
  `now`. Open from `opens_at` on, inclusive; closed from `closes_at` on,
  inclusive. Never `{:closed, :full}`: see the moduledoc.
  """
  @spec status(map(), DateTime.t()) :: :open | {:closed, :inactive | :not_open_yet | :ended}
  def status(form, now \\ DateTime.utc_now())

  def status(%{active: false}, _now), do: {:closed, :inactive}
  def status(form, now), do: schedule_status(form, now)

  @doc """
  `:open`, or `{:closed, reason}` from `form`'s schedule alone at `now`. See
  `status/2`.
  """
  @spec schedule_status(map(), DateTime.t()) :: :open | {:closed, :not_open_yet | :ended}
  def schedule_status(form, now \\ DateTime.utc_now()) do
    opens_at = Map.get(form, :opens_at)
    closes_at = Map.get(form, :closes_at)

    cond do
      match?(%DateTime{}, opens_at) and DateTime.compare(now, opens_at) == :lt ->
        {:closed, :not_open_yet}

      match?(%DateTime{}, closes_at) and DateTime.compare(now, closes_at) != :lt ->
        {:closed, :ended}

      true ->
        :open
    end
  end

  @doc """
  `{:closed, :uploads_off}` when `form` (fields loaded) has a required file
  field and can't take files now, else `:open`. See the moduledoc.
  """
  @spec uploads_status(map()) :: :open | {:closed, :uploads_off}
  def uploads_status(form) do
    if Uploads.required_file_field?(form) and not Uploads.available_for?(form),
      do: {:closed, :uploads_off},
      else: :open
  end

  @doc """
  `status/2`, then `uploads_status/1`: every reason a page can know `form`
  (fields loaded) is closed for.
  """
  @spec render_status(map(), DateTime.t()) ::
          :open | {:closed, :inactive | :not_open_yet | :ended | :uploads_off}
  def render_status(form, now \\ DateTime.utc_now()) do
    with :open <- status(form, now), do: uploads_status(form)
  end

  @doc "Whether `form` has a schedule at all, so its open state can change with the clock."
  @spec scheduled?(map()) :: boolean()
  def scheduled?(form),
    do: not is_nil(Map.get(form, :opens_at)) or not is_nil(Map.get(form, :closes_at))

  @doc """
  Whether `/forms/<slug>` and the form's embed answer with the form or its
  closed message, rather than "Form not found": an active form, or an inactive
  one with a saved closed message (`KilnCMS.CMS.Form`'s `:closed_by_slug`).
  The schedule plays no part, so this isn't whether the form is open; that is
  `status/2`.
  """
  @spec answers_publicly?(map()) :: boolean()
  def answers_publicly?(%{active: true}), do: true
  def answers_publicly?(form), do: Map.get(form, :closed_message) not in [nil, ""]

  @doc """
  What a visitor reads while `form` is closed: its `closed_message`, or a
  translated default that fits `reason`. A form closed because it can't take
  files (`:uploads_off`) always reads the default.
  """
  @spec closed_text(map(), reason() | nil) :: String.t()
  def closed_text(form, reason \\ nil)

  # Never the form's own message: an admin wrote that for a form they closed,
  # and this one is closed by the server it runs on.
  def closed_text(_form, :uploads_off), do: default_text(:uploads_off)

  def closed_text(form, reason) do
    case Map.get(form, :closed_message) do
      message when is_binary(message) and message != "" -> message
      _none -> default_text(reason)
    end
  end

  defp default_text(:not_open_yet), do: gettext("This form isn't open yet.")
  defp default_text(:full), do: gettext("This form has received all the entries it can take.")

  defp default_text(:uploads_off),
    do: gettext("This form can't take files right now, so it is closed. Try again later.")

  defp default_text(_reason), do: gettext("This form is no longer accepting submissions.")

  @doc "`reason` as the JSON API spells it."
  @spec reason_text(reason()) :: String.t()
  def reason_text(reason)
      when reason in [:inactive, :not_open_yet, :ended, :full, :uploads_off],
      do: Atom.to_string(reason)
end
