defmodule KilnCMSWeb.FormRedirectMessages do
  @moduledoc """
  Why a form's redirect, or a site's list of redirect sites, was refused
  (#2264), in the admin's language.

  The validations' own messages are English. Their errors also carry a `reason`
  in `vars`, and the console shows the message here for it
  (`KilnCMS.CMS.Validations.FormRedirect` and `RedirectOrigins`).
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Forms.Redirect

  @doc """
  The message for a save refused because of its redirect, or `nil` when the
  error is about something else too.
  """
  @spec redirect_error(term()) :: String.t() | nil
  def redirect_error(error) do
    with [%{field: :redirect_url, vars: vars}] <- errors(error),
         reason when not is_nil(reason) <- vars[:reason] do
      redirect(reason)
    else
      _another_error -> nil
    end
  end

  @doc "The message for a refused list entry, or `nil` for any other error."
  @spec origins_error(term()) :: String.t() | nil
  def origins_error(error) do
    with [%{field: :redirect_origins, vars: vars}] <- errors(error),
         reason when not is_nil(reason) <- vars[:reason] do
      origin(reason, vars[:entry])
    else
      _another_error -> nil
    end
  end

  @doc "Why a redirect was refused."
  @spec redirect(Redirect.reason()) :: String.t()
  def redirect(:invalid) do
    gettext(
      "Enter a path on this site that starts with one / (like /thanks), or a full address that starts with https://. Encode spaces and accented letters, and leave out quotes, backslashes, encoded slashes (%2F) and dot segments like /../."
    )
  end

  def redirect(:https_required),
    do: gettext("A full address must start with https://.")

  def redirect(:own_form),
    do: gettext("A form can't redirect to its own address. Choose another page.")

  def redirect(:origin_not_allowed) do
    gettext(
      "That address isn't on this site, and its site isn't on the list in Form settings. Add its site there first, or use a path on this site."
    )
  end

  def redirect(:origins_unavailable) do
    gettext(
      "The list of allowed redirect sites couldn't be read, so this address couldn't be checked. Nothing was saved. Try again."
    )
  end

  @doc "Why an entry in a site's list was refused."
  @spec origin(:invalid | :duplicate, String.t()) :: String.t()
  def origin(:invalid, entry) do
    gettext(
      "“%{entry}” isn't an exact site address. Use https:// and the host (like https://example.com), with a port only if it isn't 443, and nothing after it. Wildcards aren't allowed.",
      entry: entry
    )
  end

  def origin(:duplicate, entry),
    do: gettext("“%{entry}” is on the list more than once.", entry: entry)

  defp errors(error), do: error |> Ash.Error.to_error_class() |> Map.get(:errors, [])
end
