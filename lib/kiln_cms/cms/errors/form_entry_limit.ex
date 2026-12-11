defmodule KilnCMS.CMS.Errors.FormEntryLimit do
  @moduledoc """
  A form submission refused by one of its form's entry limits (#2264,
  `KilnCMS.CMS.Changes.EnforceFormEntryLimits`): `limit` is `:total` (the form
  holds `max_entries` entries) or `:per_email` (the address in `field` has
  sent the form `max_entries_per_email` times).

  Its own type, so `KilnCMS.Forms.submit/3` tells it apart from every other
  refusal by its struct, never by its message text.
  """
  use Splode.Error, fields: [:limit, :field], class: :invalid

  @impl true
  def message(%{limit: :total}), do: "the form has received all the entries it can take"

  def message(%{limit: :per_email, field: field}),
    do: "#{field} has already been used to send this form"
end
