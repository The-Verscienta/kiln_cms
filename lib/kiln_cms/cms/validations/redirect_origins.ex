defmodule KilnCMS.CMS.Validations.RedirectOrigins do
  @moduledoc """
  Refuses a `KilnCMS.CMS.SiteFormRedirects` list with an entry that isn't an
  exact origin, or the same origin twice (#2264).

  `KilnCMS.CMS.Validations.CspOrigins` alone is too wide here: it allows
  `https://*.example.com`, and a redirect's site must match exactly.
  `KilnCMS.Forms.Redirect.origin/1` starts with it and adds the rest. This runs
  after `KilnCMS.CMS.Changes.NormalizeRedirectOrigins`, so two spellings of one
  origin are found as a duplicate.

  Each error names the entry, and its `vars` carry its `reason` (`:invalid` or
  `:duplicate`). The console shows a translated message for it
  (`KilnCMSWeb.FormRedirectMessages`).
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Forms.Redirect

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :redirect_origins) do
      origins when is_list(origins) -> check(origins)
      _unset -> :ok
    end
  end

  @impl true
  def describe(_opts), do: [message: "must be exact origins, each listed once", vars: []]

  defp check(origins) do
    invalid = Enum.find(origins, &(Redirect.origin(&1) == :error))
    duplicate = List.first(origins -- Enum.uniq(origins))

    cond do
      invalid -> {:error, error(:invalid, invalid)}
      duplicate -> {:error, error(:duplicate, duplicate)}
      true -> :ok
    end
  end

  defp error(reason, entry) do
    InvalidAttribute.exception(
      field: :redirect_origins,
      message: message(reason),
      vars: [reason: reason, entry: entry]
    )
  end

  defp message(:invalid) do
    "%{entry} is not an exact site address. Use https://, the host and, if it " <>
      "isn't 443, the port, with nothing after it (no path and no wildcard)"
  end

  defp message(:duplicate), do: "%{entry} is listed more than once"
end
