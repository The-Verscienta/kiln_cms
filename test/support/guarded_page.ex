defmodule KilnCMS.GuardedPage do
  @moduledoc """
  The `pages` table through a resource whose every write is atomic, guarded by
  `KilnCMS.CMS.Validations.KnownState` (#4084).

  No content action is fully atomic (each has a change that needs the record
  loaded), so the guard's `atomic/3` has no path through one. This is the
  action a later release might add: it also sets a state this release knows,
  which must not get it past the guard. On a domain no config lists, and never
  migrated, so nothing outside its test sees it.
  """

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource KilnCMS.GuardedPage
    end
  end

  use Ash.Resource, domain: __MODULE__.Domain, data_layer: AshPostgres.DataLayer

  postgres do
    table "pages"
    repo KilnCMS.Repo
    migrate? false
  end

  actions do
    defaults [:read, :destroy]

    update :to_draft do
      accept [:title]
      change set_attribute(:state, :draft)
    end
  end

  validations do
    validate KilnCMS.CMS.Validations.KnownState, on: [:update, :destroy]
  end

  attributes do
    uuid_primary_key :id
    attribute :title, :string, public?: true

    attribute :state, KilnCMS.Types.KnownAtom do
      constraints one_of: KilnCMS.CMS.Content.states()
      allow_nil? false
    end
  end
end
