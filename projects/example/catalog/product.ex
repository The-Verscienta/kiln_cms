defmodule Example.Catalog.Product do
  @moduledoc """
  A Product — one of the fictional "Acme" company's catalog items. All of its
  baseline behaviour (block editor, publishing workflow, version history,
  search, and the standard relationships) comes from `KilnCMS.CMS.Content`;
  it is registered on the `Example.Catalog` domain so the reusable KilnCMS
  core stays project-agnostic.

  The type-specific opt-ins here are the ones the macro leaves off by
  default:

    * `schema_org_type: "Product"` — the fired JSON-LD node describes a
      product instead of the macro's `"Article"` default.
    * `alias_pattern` — a multi-segment `path_alias` driven by the `category`
      custom field (`example_field_definitions.exs`), e.g.
      `/products/hardware/widget-pro`. `[field:category]` resolves through
      the same custom-field registry every other pattern token does.
    * `seo_title_pattern` — every product's delivered `<title>` carries the
      brand suffix without repeating it in each record.

  `example_import.exs` seeds one product gated by `audience: :member` and
  one gated by `access_password_hash` — both are plain attributes on
  `KilnCMS.CMS.Content`, not resource-code opt-ins, so they're demonstrated
  in the seed data rather than here.

  `:retag` is the worked example of an overlay update action that must
  reach the trash (#2530). Every update action refuses a trashed row by
  default (`KilnCMS.CMS.Changes.RefuseTrashed`); this one carries
  `KilnCMS.CMS.Changes.AllowTrashedWrites`, so a catalogue-wide keyword
  sweep rewrites trashed products too and a restored one comes back with
  the current keywords.

  It is shaped like core's backfills (`:resnapshot_media`), because most of
  the rows a sweep touches are live: it keeps the search text in step
  (`SetSearchText`, the keywords are in its top-weighted bucket), loses to
  an editor's save in between rather than overwriting it
  (`UnchangedSinceRead`), keeps `updated_at`, and re-fires a published
  product only when the row the write returned is out of the trash
  (`FireArtifacts`, `skip_trashed: true`), so a trashed product's purged
  artifacts stay purged. Like those backfills it sends no webhook.
  """
  use KilnCMS.CMS.Content,
    type: :product,
    domain: Example.Catalog,
    excerpt?: true,
    schema_org_type: "Product",
    alias_pattern: "/products/[field:category]/[slug]",
    seo_title_pattern: "[title] · Acme"

  actions do
    update :retag do
      description "Rewrites a product's SEO keywords, in or out of the trash."
      require_atomic? false
      accept [:seo_keywords]

      change {KilnCMS.CMS.Changes.AllowTrashedWrites,
              reason:
                "a catalogue-wide keyword sweep covers trashed products, so a restored one " <>
                  "comes back with the current keywords"}

      change KilnCMS.CMS.Changes.UnchangedSinceRead
      change KilnCMS.CMS.Changes.SetSearchText
      change KilnCMS.CMS.Changes.KeepUpdatedAt
      change {KilnCMS.CMS.Changes.FireArtifacts, only_when: :published, skip_trashed: true}
    end
  end
end
