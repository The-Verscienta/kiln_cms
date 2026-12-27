defmodule KilnCMS.AdminAllowlistFixtures do
  @moduledoc """
  Puts a site's admin allowlist in force for a test, the way an admin does it
  since #2494: save it, and when the save narrowed the list (turning it on,
  for one) and went pending, confirm it from the same address. The save's
  `context:` must carry a `client_ip` the new list admits, which the lock-out
  check already requires.

  For a test about the pending step itself, call
  `KilnCMS.CMS.save_site_admin_allowlist/2` directly.
  """
  alias KilnCMS.CMS

  @doc "Save `attrs` and confirm a pending result. `{:ok, row}` or the first error."
  def apply_admin_allowlist(attrs, opts) do
    with {:ok, row} <- CMS.save_site_admin_allowlist(attrs, opts) do
      if row.pending_at,
        do: CMS.confirm_site_admin_allowlist(row, %{pending_at: row.pending_at}, live(opts)),
        else: {:ok, row}
    end
  end

  # A confirm needs the live connection's address as well (#3941): the save's,
  # unless the context names one.
  defp live(opts) do
    Keyword.update(opts, :context, %{}, fn context ->
      if context[:client_ip],
        do: Map.put_new(context, :socket_ip, context.client_ip),
        else: context
    end)
  end

  @doc "`apply_admin_allowlist/2`, raising on an error."
  def apply_admin_allowlist!(attrs, opts) do
    case apply_admin_allowlist(attrs, opts) do
      {:ok, row} -> row
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end
end
