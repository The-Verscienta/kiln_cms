defmodule KilnCMS.CMS.SiteFormRedirects do
  @moduledoc """
  The other sites this site's forms may send a visitor to after a submission
  (#2264).

  A form's `redirect_url` may always be a path on its own site. To be an
  address on any other site, that site's origin must be listed here: up to 16
  exact origins (scheme, host and port), never a wildcard, a prefix or a
  suffix. `[]`, or no row, allows this site only. The operator has no setting
  above or below this one; each site's admins decide it for their own forms.

  `KilnCMS.Forms.Redirect` is the only reader: when a form's redirect is saved,
  and again before every redirect, so removing an origin stops its redirects at
  once. Both reads run as `KilnCMS.Forms.system/0` with
  `authorize_with: :error`, because a refused read would otherwise answer "no
  row", which looks like an empty list.

  Entries are stored in one form (`KilnCMS.CMS.Changes.NormalizeRedirectOrigins`)
  and checked by `KilnCMS.CMS.Validations.RedirectOrigins`. Edited on
  `/editor/forms/settings`.
  """
  # The shared one-row-per-org shape comes from `KilnCMS.CMS.OrgSettings`
  # (#1080). `system_actions:` admits exactly `read`, never a write, so
  # changing where a site's forms may send people stays an admin act.
  use KilnCMS.CMS.OrgSettings,
    table: "site_form_redirects",
    accept: [:redirect_origins],
    read: :admin,
    save_changes: [KilnCMS.CMS.Changes.NormalizeRedirectOrigins],
    admin_columns: [:redirect_origins, :updated_at],
    system_actions: [read: :forms]

  validations do
    validate KilnCMS.CMS.Validations.RedirectOrigins
  end

  attributes do
    # The same bounds as `Form.embed_origins`: 16 entries at the 253-character
    # DNS name limit. Unlike that list, "unset" and "empty" mean the same thing
    # here, so there is no `nil`.
    attribute :redirect_origins, {:array, :string},
      allow_nil?: false,
      default: [],
      public?: true,
      constraints: [max_length: 16, items: [max_length: 253]]
  end
end
