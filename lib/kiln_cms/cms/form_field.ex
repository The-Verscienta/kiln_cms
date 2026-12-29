defmodule KilnCMS.CMS.FormField do
  @moduledoc """
  One typed field on an admin-defined `Form` (`/editor/forms`): machine name
  (the key in each submission's `data` map), label, value type, whether it's
  required, select options, help text, display order, and an optional
  `condition` that shows or hides it based on earlier answers
  (`KilnCMS.CMS.FormFieldCondition`, #2262). Validated + coerced
  on every submission by `KilnCMS.Forms` — the form cousin of
  `FieldDefinition`, kept separate so public form rendering never loosens the
  content-schema policies.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource]

  # Submission value types — JSON-native, public-input-friendly (no media /
  # reference pickers on anonymous forms).
  #
  # `:radio`/`:checkboxes`/`:phone`/`:url`/`:hidden`/`:number`/`:rating` were
  # added in #2261. `field_type` is stored as text, so a new value needs no
  # enum migration. It is a `KilnCMS.Types.KnownAtom` (#2262), so a value a
  # newer release adds loads here as a `KilnCMS.Types.UnknownAtom` instead of
  # failing every read of the form; every reader skips such a row
  # (`KilnCMS.Forms.known_fields/1`). A new value still ships at least one
  # release after this switch (docs/releasing.md, "New values in an atom
  # column"). `:time` and `:datetime` are the first such values: they must not
  # be released together with the switch. `:page_break` (#2266) is not an
  # input: it splits the form into steps, its `label` the step's title and
  # its `help_text` the step's description. Every reader of a form's input
  # fields skips it (`KilnCMS.Forms.Logic.input_fields/1`); a release without
  # it loads it as an `UnknownAtom` and shows the form on one page. `:file`
  # (#2263) takes one uploaded file (`KilnCMS.Forms.Uploads`): the entry's
  # `data` holds its name, and a `KilnCMS.CMS.FormFile` row its bytes. A
  # release without it skips the field, and so stores no file.
  @field_types [
    :string,
    :text,
    :email,
    :integer,
    :boolean,
    :date,
    :time,
    :datetime,
    :select,
    :radio,
    :checkboxes,
    :phone,
    :url,
    :hidden,
    :number,
    :rating,
    :file,
    :page_break
  ]

  @doc "The value types a form field may declare."
  @spec field_types() :: [atom()]
  def field_types, do: @field_types

  admin do
    resource_group :content
    table_columns [:form_id, :name, :label, :field_type, :required, :position]
    label_field :label
  end

  postgres do
    table "form_fields"
    repo KilnCMS.Repo

    references do
      reference :form, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    default_accept [
      :form_id,
      :name,
      :label,
      :field_type,
      :required,
      :options,
      :help_text,
      :position,
      :placeholder,
      :default_value,
      :width,
      :min_value,
      :max_value,
      :step,
      :no_past,
      :earliest_date,
      :latest_date,
      :earliest_time,
      :latest_time,
      :slot_minutes,
      :condition
    ]

    create :create, primary?: true

    update :update do
      primary? true
      require_atomic? false

      # A rename carries the form's autoresponder template along (#2343),
      # and the conditions of the fields that name it (#2262).
      change KilnCMS.CMS.Changes.RewriteAutoresponderTokens
      change KilnCMS.CMS.Changes.RewriteConditionReferences
    end

    destroy :destroy do
      primary? true
      require_atomic? false
    end

    # All fields of one form, in display order (public rendering + coercion).
    read :for_form do
      argument :form_id, :uuid, allow_nil?: false
      filter expr(form_id == ^arg(:form_id))
      prepare build(sort: [position: :asc, name: :asc])
    end
  end

  policies do
    bypass KilnCMS.CMS.Checks.OrgAdmin do
      authorize_if always()
    end

    # Fields render on public forms, so `:for_form` stays open to anonymous
    # visitors — but only for a form that is actually public. This mirrors the
    # parent's rule (`Form` grants anonymous reads through `:active_by_slug`,
    # which filters `active == true`); previously the child granted every read
    # unconditionally, so the fields of an *inactive* form were readable
    # directly (#565).
    #
    # One policy over *every* read action, not a narrower one for `:for_form`:
    # the public render path is `Forms.get_active/2`, which loads `[:fields]` as
    # an anonymous but **authorized** read, and a relationship load runs the
    # resource's primary `:read`. Splitting the grant per action would leave that
    # load matching an editors-only policy and silently render a form with no
    # fields — a load filters rather than errors, so nothing would announce it.
    #
    # The submission pipeline, the autoresponder and its template validation
    # read a form's fields — active or not — through `:for_form` as
    # `KilnCMS.Forms.system/0` (#1659), admitted by name.
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgEditor
      authorize_if expr(form.active == true)
      forbid_unless action(:for_form)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :forms}
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_if always()
    end
  end

  changes do
    # Embedded on arbitrary published pages via the :form block — bust wide.
    change KilnCMS.CMS.Changes.BustFormCache, on: [:create, :update, :destroy]
  end

  validations do
    # `name` keys the submission data map and is echoed in the public schema.
    validate match(:name, ~r/\A[a-z][a-z0-9_]*\z/) do
      message "must be lowercase letters, digits and underscores, starting with a letter"
    end

    # Choices for select/radio/checkboxes, the range attributes of
    # number/rating, the limits of date/time/datetime, and the hidden-field
    # rules (#2261). A FormField-specific
    # module: `SelectOptions` stays as FieldDefinition's.
    validate KilnCMS.CMS.Validations.FormFieldConfig

    # The reserved names — the honeypot's (#2267) and `locale` (#2716) — on
    # every type. Only when the name is being chosen (create, rename,
    # retype): a field that already carries one keeps its label edits and
    # reorders. See the module.
    validate KilnCMS.CMS.Validations.ReservedFieldName

    # Deleting a field (or moving it to another form) that an enabled
    # autoresponder still names would blank that token in every
    # confirmation (#2343). So would a write to any field that leaves one the
    # email may no longer repeat: a retype, or another email field before it.
    validate KilnCMS.CMS.Validations.AutoresponderFieldInUse, on: [:create, :update, :destroy]

    # A condition names only earlier fields of the same form, with an
    # operator that fits each one's type; and a field another field's
    # condition names can't be deleted, moved away, retyped out from under
    # that operator, or put after it (#2262). See the module.
    validate KilnCMS.CMS.Validations.FormFieldCondition, on: [:create, :update, :destroy]
  end

  # Multi-tenancy (epic #336): a field belongs to the same site as its form.
  # `global?: true` keeps the tenant optional; tenant-less reads/writes land in
  # the default org.
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set from the tenant (propagated from
    # the parent form on create), else the default org.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    attribute :name, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    attribute :label, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # `KnownAtom`, not `:atom`: see `@field_types` above.
    attribute :field_type, KilnCMS.Types.KnownAtom do
      constraints one_of: @field_types
      default :string
      allow_nil? false
      public? true
    end

    attribute :required, :boolean, allow_nil?: false, default: false, public?: true
    attribute :options, {:array, :string}, allow_nil?: false, default: [], public?: true

    attribute :help_text, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.paragraph()]

    attribute :position, :integer, allow_nil?: false, default: 0, public?: true

    attribute :placeholder, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # Pre-filled value: the input's initial value ("true" pre-checks a boolean,
    # a select pre-picks the matching option). Stored as text; submission-time
    # coercion in `KilnCMS.Forms` applies to whatever value comes back.
    attribute :default_value, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.line()]

    # Display width on the public form's 6-column grid.
    attribute :width, :atom do
      constraints one_of: [:full, :half, :third]
      default :full
      allow_nil? false
      public? true
    end

    # Range for `:number` (any of the three, all optional) and `:rating`
    # (`max_value` = the star count, nil -> 5). Nullable, nil for every other
    # type — `Validations.FormFieldConfig` enforces both.
    attribute :min_value, :float, public?: true
    attribute :max_value, :float, public?: true
    attribute :step, :float, public?: true

    # The limits of `:date`, `:time` and `:datetime`; `KilnCMS.Forms.DateLimits`
    # says which type takes which. Not the range above: its floats can't hold
    # a datetime's dates and times, and a release without these columns
    # refuses a range on these types.
    attribute :no_past, :boolean, allow_nil?: false, default: false, public?: true
    attribute :earliest_date, :date, public?: true
    attribute :latest_date, :date, public?: true
    attribute :earliest_time, :time, public?: true
    attribute :latest_time, :time, public?: true
    attribute :slot_minutes, :integer, public?: true

    # When the field is shown (#2262): show or hide it while a rule on
    # earlier answers holds. `nil` is always shown. Public on an active form,
    # like the rest of the field: the headless schema hands it to front ends.
    attribute :condition, KilnCMS.CMS.FormFieldCondition, public?: true

    timestamps()
  end

  relationships do
    # The owning organization — the tenant axis is the `org_id` attribute above.
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    belongs_to :form, KilnCMS.CMS.Form do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_form_field, [:form_id, :name]
  end
end
