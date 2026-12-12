defmodule KilnCMS.CMS.Changes.AllowTrashedWrites do
  @moduledoc """
  Marks one update action of a content resource as allowed to write a row in
  the trash (#2530). It changes nothing itself: `KilnCMS.CMS.Changes.RefuseTrashed`
  reads it off the action's definition and leaves that action without its
  `is_nil(archived_at)` row filter.

  For an update action an overlay adds to its own content type that writes
  trashed rows on purpose, such as a maintenance pass that must reach the
  trash too or a restored record would come back stale:

      update :retag_catalogue do
        require_atomic? false
        accept [:seo_keywords]

        change {KilnCMS.CMS.Changes.AllowTrashedWrites,
                reason: "the keyword sweep covers trashed products, so a restored one is current"}
      end

  `:reason` is required: say why the action must reach the trash, as core
  does for each of its own exemptions in `RefuseTrashed`. A marker without
  one is a compile-time warning (`KilnCMS.CMS.Verifiers.AllowTrashedWritesMarker`),
  which a `--warnings-as-errors` build turns into a failure.

  Put it in an update action's own `change` list. `RefuseTrashed` reads
  nothing else, so the verifier refuses a marker in the resource-wide
  `changes` block or on another kind of action, where it would exempt
  nothing. Only the action definition counts, never anything the caller
  passes: a context key or an argument could be set by whoever runs the
  action, and would turn the guard into an option.

  An opted-out action takes live and trashed rows alike, from a struct read
  before or after the trash. What it must not do to a trashed row is up to
  the action: its artifacts were purged when it was trashed, so an action
  that fires should use `{KilnCMS.CMS.Changes.FireArtifacts, skip_trashed: true}`,
  and one that sends webhooks or bumps `updated_at` should not do so for a
  trashed row. See `docs/overlay-contract.md`.
  """
  use Ash.Resource.Change

  @schema [
    reason: [
      type: :string,
      required: true,
      doc: "Why this action must write rows in the trash."
    ]
  ]

  @impl true
  def init(opts) do
    case Spark.Options.validate(opts, @schema) do
      {:ok, opts} ->
        if String.trim(opts[:reason]) == "",
          do: {:error, "#{inspect(__MODULE__)} needs a non-empty :reason"},
          else: {:ok, opts}

      {:error, error} ->
        {:error, Exception.message(error)}
    end
  end

  @impl true
  def change(changeset, _opts, _context), do: changeset

  @impl true
  def atomic(changeset, _opts, _context), do: {:ok, changeset}
end
