defmodule KilnCMS.CMS.ReadbackTarget do
  @moduledoc """
  The opt-in for **read-back checks** (#3951): one webhook endpoint, one content
  type, the address its pages live at, and what the consumer agreed to do with
  a page when its document is withdrawn.

  Saving a target is the approval. With one in place, every publish, live edit
  and withdrawal the endpoint is told about is followed by a look at the page
  (`KilnCMS.Readback`), recorded as a `KilnCMS.CMS.ReadbackCheck`. With none,
  Kiln makes no such request.

  Managed by the admins of the site only, like the endpoint it belongs to. It
  is on no API. The endpoint and the content type are fixed at create: another
  pair is another target. An update is refused when the target is no longer the
  one the admin was shown (`KilnCMS.CMS.Changes.ReadbackTargetUnchanged`).
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource]

  use Gettext, backend: KilnCMSWeb.Gettext

  admin do
    resource_group :system
    table_columns [:document_type, :url_template, :withdrawal_condition, :active]
  end

  postgres do
    table "readback_targets"
    repo KilnCMS.Repo

    references do
      # The approval was for that endpoint; without it there is nothing to ask.
      reference :endpoint, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:endpoint_id, :document_type, :url_template, :withdrawal_condition, :active]
      validate KilnCMS.CMS.Validations.ReadbackUrlTemplate
      validate KilnCMS.CMS.Validations.ReadbackDocumentType
      # After authorization, so someone who may not manage targets is told
      # that, and not which endpoints exist.
      validate KilnCMS.CMS.Validations.ReadbackTargetInRequestOrg, before_action?: true
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:url_template, :withdrawal_condition, :active]
      validate KilnCMS.CMS.Validations.ReadbackUrlTemplate
      validate KilnCMS.CMS.Validations.ReadbackTargetInRequestOrg, before_action?: true
      change KilnCMS.CMS.Changes.ReadbackTargetUnchanged
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      validate KilnCMS.CMS.Validations.ReadbackTargetInRequestOrg, before_action?: true
    end
  end

  policies do
    # Admin-only, like the endpoint. The webhook pipeline reads targets (which
    # addresses to check, and again right before each look); it can never
    # approve one, re-point one or switch one on.
    policy always() do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin

      forbid_unless action(:read)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :webhooks}
    end
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # The public type name, which is the event namespace (`page`, or a dynamic
    # type's name).
    attribute :document_type, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.Limits.identifier()
    end

    # `https://www.example.com/{locale}/blog/{slug}` (`KilnCMS.Readback.Template`).
    attribute :url_template, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.Limits.url()
    end

    # What proves a withdrawal: the page answers 404 or 410 (`:gone`), or it
    # carries the explicit withdrawn marker (`:marker`). "The marker is
    # missing" is deliberately not offered: a site that never added one would
    # pass.
    attribute :withdrawal_condition, KilnCMS.Types.KnownAtom do
      allow_nil? false
      default :gone
      public? true
      constraints one_of: [:gone, :marker]
    end

    attribute :active, :boolean, allow_nil?: false, default: true, public?: true

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    belongs_to :endpoint, KilnCMS.CMS.WebhookEndpoint do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_endpoint_type, [:endpoint_id, :document_type] do
      field_names [:document_type]
      message dgettext_noop("errors", "already has a page address for this endpoint")
    end
  end
end
