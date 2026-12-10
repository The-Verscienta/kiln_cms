defmodule KilnCMS.Accounts.Changes.NormalizeCustomDomain do
  @moduledoc """
  Store an organization's `custom_domain` the way a request names it (#3281):
  trimmed, without the trailing dot of a rooted name, and downcased.

  Tenant resolution normalizes the request host the same way and then matches
  `custom_domain` exactly, so `WWW.Acme.com` stored as written never matched
  the `www.acme.com` a browser sends: the site fell back to the default org,
  or was refused under strict host matching. Hostnames are case-insensitive,
  so downcasing changes nothing about which host is meant.

  Runs only when the domain is being set. Rows stored before this change are
  reported by `KilnCMS.Accounts.CustomDomainAudit` (`mix kiln.org_domains`).
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :custom_domain) do
      case Ash.Changeset.get_attribute(changeset, :custom_domain) do
        domain when is_binary(domain) ->
          Ash.Changeset.force_change_attribute(changeset, :custom_domain, normalize(domain))

        _other ->
          changeset
      end
    else
      changeset
    end
  end

  @doc """
  Trim, drop one trailing dot and downcase a domain — the form tenant
  resolution looks it up in. Anything that is not a string passes through.
  """
  @spec normalize(term()) :: term()
  def normalize(domain) when is_binary(domain),
    do: domain |> String.trim() |> String.trim_trailing(".") |> String.downcase()

  def normalize(other), do: other
end
