defmodule Mix.Tasks.Kiln.Links.Backfill do
  @shortdoc "Write the reference edges for :reference custom field values (--reconcile: nested too)"

  @moduledoc """
  Write a `content_links` edge for every top-level `:reference` custom field
  value that has none, single or list, realign the position and link values
  of the edges that drifted, and delete the reference edges no stored value
  holds (#1594, #2742).

      mix kiln.links.backfill
      mix kiln.links.backfill --reconcile

  The upgrade to 1.1 runs this once, as a data migration. Run it again after
  restoring a backup taken before the upgrade, or after writing
  `custom_fields` outside the application (a raw SQL import). Idempotent.

  ## `--reconcile`

  Runs the backfill above, then also writes the missing edges of references
  inside group rows and flexible items (#2282, #3357), exactly as saving each
  record would. Every org and every content type with a group or flexible
  field is walked in batches, trashed records included. It only inserts
  edges: it never deletes one, and it never writes the records themselves (no
  version, no `updated_at`, no webhook, no re-fire). Use it on an install
  that lost those edges to the 1.12.1 backfill. Prints the records visited
  and the edges written; a second run writes none.
  See `KilnCMS.CMS.ContentLinks.Backfill.insert_nested/1`.

  Run either mode in a quiet period. A save landing mid-run can be realigned
  to the position or link values its value held when the run read it, and a
  save that removes a target can be crossed by the run's insert, which leaves
  a stale edge holding an `on_target_delete: :restrict` target. Either lasts
  until that record's next changing save. A save that writes the same nested
  edge as `--reconcile` makes the run stop on that batch, never duplicate the
  edge; run it again.
  See `KilnCMS.CMS.ContentLinks.Backfill`.

  In a release (no Mix), the default mode only:
  `bin/kiln_cms eval 'KilnCMS.Release.backfill_reference_links()'`.
  """
  use Mix.Task

  alias KilnCMS.CMS.ContentLinks.Backfill

  @requirements ["app.start"]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: [reconcile: :boolean])

    %{inserted: inserted, updated: updated, deleted: deleted} = Backfill.run()

    Mix.shell().info(
      "Reference links: #{inserted} written, #{updated} realigned, #{deleted} removed."
    )

    if opts[:reconcile] do
      %{visited: visited, inserted: nested} = Backfill.insert_nested()

      Mix.shell().info(
        "Nested reference links: #{visited} records visited, #{nested} written, 0 removed."
      )
    end
  end
end
