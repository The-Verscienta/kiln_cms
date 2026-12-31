defmodule KilnCMS.NewerReleaseRows do
  @moduledoc """
  Rows a newer release wrote, for testing how this one reads them (#2509).

  A security event, a notification, a custom field definition (#2605), a
  section layout (#3060) or an API key scope (#2604) this release does not
  know cannot be made through the resource (input stays strict), so it is
  inserted or set as raw SQL, the way the newer release's code would have
  stored it. The stored name is a string no code in this VM names as an atom.
  """

  @unknown "zz_from_a_newer_release_2509"

  @doc "The stored name of the type this release does not know."
  @spec unknown() :: String.t()
  def unknown, do: @unknown

  @doc """
  Insert a `security_events` row with `type` (default `unknown/0`). Takes
  `:org_id`, `:actor_id`, `:actor_label`, `:target_type`, `:target_id`,
  `:ip`, `:user_agent`, `:metadata`, `:inserted_at`. Returns its id.
  """
  @spec security_event!(map()) :: Ecto.UUID.t()
  def security_event!(attrs \\ %{}) do
    id = Ecto.UUID.generate()

    KilnCMS.Repo.query!(
      """
      INSERT INTO security_events
        (id, org_id, type, actor_id, actor_label, target_type, target_id, ip,
         user_agent, metadata, inserted_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
      """,
      [
        dump(id),
        dump(Map.get(attrs, :org_id, KilnCMS.Accounts.default_org_id())),
        Map.get(attrs, :type, @unknown),
        dump(attrs[:actor_id]),
        attrs[:actor_label],
        attrs[:target_type],
        dump(attrs[:target_id]),
        attrs[:ip],
        attrs[:user_agent],
        Map.get(attrs, :metadata, %{}),
        Map.get(attrs, :inserted_at, DateTime.utc_now())
      ]
    )

    id
  end

  @doc """
  Insert an unread `notifications` row for `user_id` with `event` (default
  `unknown/0`). Takes `:org_id`, `:event`, `:actor_id`, `:actor_name`,
  `:title`, `:read_at`. Returns its id.
  """
  @spec notification!(Ecto.UUID.t(), map()) :: Ecto.UUID.t()
  def notification!(user_id, attrs \\ %{}) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    KilnCMS.Repo.query!(
      """
      INSERT INTO notifications
        (id, org_id, user_id, event, content_type, content_id, title, actor_id,
         actor_name, read_at, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $11)
      """,
      [
        dump(id),
        dump(Map.get(attrs, :org_id, KilnCMS.Accounts.default_org_id())),
        dump(user_id),
        Map.get(attrs, :event, @unknown),
        "page",
        dump(Ecto.UUID.generate()),
        Map.get(attrs, :title, "From a newer release"),
        dump(attrs[:actor_id]),
        attrs[:actor_name],
        attrs[:read_at],
        now
      ]
    )

    id
  end

  @doc """
  The stored name of a custom field type this release does not know (#2605):
  no atom of it exists in this VM.
  """
  @spec unknown_field_type() :: String.t()
  def unknown_field_type, do: "zz_field_type_from_a_newer_release_2605"

  @doc """
  Insert a `field_definitions` row whose `field_type` (default
  `unknown_field_type/0`) this release may not know (#2605). Takes `:org_id`,
  `:content_type` (a type name, default `"page"`; pass `nil` with
  `:type_definition_id`), `:type_definition_id`, `:link_of_id`,
  `:group_of_id`, `:name`, `:label`, `:field_type`, `:private`,
  `:validation`, `:position`, `:section`. Returns its id.
  """
  @spec field_definition!(map()) :: Ecto.UUID.t()
  def field_definition!(attrs \\ %{}) do
    id = Ecto.UUID.generate()

    KilnCMS.Repo.query!(
      """
      INSERT INTO field_definitions
        (id, org_id, content_type, type_definition_id, link_of_id, group_of_id,
         name, label, field_type, private, validation, position, section)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)
      """,
      [
        dump(id),
        dump(Map.get(attrs, :org_id, KilnCMS.Accounts.default_org_id())),
        Map.get(attrs, :content_type, "page"),
        dump(attrs[:type_definition_id]),
        dump(attrs[:link_of_id]),
        dump(attrs[:group_of_id]),
        Map.get(attrs, :name, "newer_#{System.unique_integer([:positive])}"),
        Map.get(attrs, :label, "From a newer release"),
        Map.get(attrs, :field_type, unknown_field_type()),
        Map.get(attrs, :private, false),
        Map.get(attrs, :validation, %{}),
        Map.get(attrs, :position, 0),
        attrs[:section]
      ]
    )

    id
  end

  @doc """
  Insert a `field_sections` row (#3060) whose compiled `content_type`
  (default `unknown/0`) this release may not register: a removed plugin's
  type. Takes `:org_id`, `:content_type`, `:type_definition_id`, `:name`,
  `:display` and `:initially`. Returns its id.
  """
  @spec field_section!(map()) :: Ecto.UUID.t()
  def field_section!(attrs \\ %{}) do
    id = Ecto.UUID.generate()

    KilnCMS.Repo.query!(
      """
      INSERT INTO field_sections
        (id, org_id, content_type, type_definition_id, name, display, "initially",
         inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, now(), now())
      """,
      [
        dump(id),
        dump(Map.get(attrs, :org_id, KilnCMS.Accounts.default_org_id())),
        Map.get(attrs, :content_type, @unknown),
        dump(attrs[:type_definition_id]),
        Map.get(attrs, :name, "newer_#{System.unique_integer([:positive])}"),
        Map.get(attrs, :display, "tab"),
        Map.get(attrs, :initially, "auto")
      ]
    )

    id
  end

  @doc """
  Set the stored `setting` of field definition `field_id` (one of the six
  `FieldDefinition.unknown_settings/1` speaks about) to `value` (default
  `unknown/0`), as a newer release that added a value would have written it
  (#3890). Returns `field_id`.
  """
  @spec field_setting!(Ecto.UUID.t(), atom(), String.t()) :: Ecto.UUID.t()
  def field_setting!(field_id, setting, value \\ @unknown)
      when setting in ~w(width format on_target_delete schema_org_property localization
                         default_source)a do
    %{num_rows: 1} =
      KilnCMS.Repo.query!("UPDATE field_definitions SET #{setting} = $1 WHERE id = $2", [
        value,
        dump(field_id)
      ])

    field_id
  end

  @doc """
  Make field definition `field_id` a row no read can load: its `validation`
  holds a JSON string where the attribute is a map. Every read of the field's
  owner then fails outright, which the tests of the section layout code's
  failure paths need (#3293). No release writes such a row: a setting a newer
  one wrote loads (#3890). Returns `field_id`.
  """
  @spec unloadable_field!(Ecto.UUID.t()) :: Ecto.UUID.t()
  def unloadable_field!(field_id) do
    %{num_rows: 1} =
      KilnCMS.Repo.query!(
        "UPDATE field_definitions SET validation = '\"broken\"'::jsonb WHERE id = $1",
        [dump(field_id)]
      )

    field_id
  end

  @doc """
  Set the stored `access` of API key `key_id` to `scope` (default
  `unknown/0`), as a newer release that added a scope would have minted it
  (#2604). The key is otherwise untouched: its secret still verifies. Returns
  `key_id`.
  """
  @spec api_key_scope!(Ecto.UUID.t(), String.t()) :: Ecto.UUID.t()
  def api_key_scope!(key_id, scope \\ @unknown) do
    %{num_rows: 1} =
      KilnCMS.Repo.query!("UPDATE api_keys SET access = $1 WHERE id = $2", [scope, dump(key_id)])

    key_id
  end

  @doc """
  Set the stored `field_type` of form field `field_id` to `type` (default
  `unknown/0`), as a newer release that added a form field type would have
  written it (#2262). Returns `field_id`.
  """
  @spec form_field_type!(Ecto.UUID.t(), String.t()) :: Ecto.UUID.t()
  def form_field_type!(field_id, type \\ @unknown) do
    %{num_rows: 1} =
      KilnCMS.Repo.query!("UPDATE form_fields SET field_type = $1 WHERE id = $2", [
        type,
        dump(field_id)
      ])

    field_id
  end

  @triggered_columns %{
    "referrer_days" => ~w(source),
    "form_submissions" => ~w(status challenge),
    "propagations" => ~w(kind cdn_status),
    "site_branding" => ~w(theme),
    "webhook_deliveries" => ~w(status),
    "federation_deliveries" => ~w(activity_type state),
    "users" => ~w(nav_preset status_marks role granted_role),
    "org_memberships" => ~w(role granted_role status),
    "invitations" => ~w(role),
    "billing_webhook_events" => ~w(provider status),
    "idempotent_requests" => ~w(status),
    "content_releases" => ~w(state),
    "release_items" => ~w(prior_state),
    "pages" => ~w(expiry_action audience state),
    "posts" => ~w(expiry_action audience state),
    "entries" => ~w(expiry_action audience state)
  }

  @audience_tables ~w(users org_memberships)

  @doc """
  Set the stored `audiences` of row `id` in `users` or `org_memberships` to
  `values` (default `[unknown/0]`), as a newer release that added an audience,
  or this one before the audience was taken out of its configured list, would
  have written it (#3508). Returns `id`.
  """
  @spec audiences!(String.t(), Ecto.UUID.t(), [String.t()]) :: Ecto.UUID.t()
  def audiences!(table, id, values \\ [@unknown]) when table in @audience_tables do
    %{num_rows: 1} =
      KilnCMS.Repo.query!("UPDATE #{table} SET audiences = $1 WHERE id = $2", [values, dump(id)])

    id
  end

  @audience_column_tables ~w(media_items newsletter_segments billing_membership_tiers)

  @doc """
  Set the stored `audience` of row `id` in `media_items`,
  `newsletter_segments` or `billing_membership_tiers` to `value` (default
  `unknown/0`), as this release wrote it before the audience was taken out of
  its configured list. The tier table's `CHECK` refuses it: shadow the table
  first (`KilnCMS.Test.ShadowTable`). Returns `id`.
  """
  @spec audience!(String.t(), Ecto.UUID.t(), String.t()) :: Ecto.UUID.t()
  def audience!(table, id, value \\ @unknown) when table in @audience_column_tables do
    %{num_rows: 1} =
      KilnCMS.Repo.query!("UPDATE #{table} SET audience = $1 WHERE id = $2", [value, dump(id)])

    id
  end

  @doc """
  Set the stored audience lists of `billing_membership_events` row `id`.
  Returns `id`.
  """
  @spec membership_event_audiences!(Ecto.UUID.t(), [String.t()], [String.t()]) :: Ecto.UUID.t()
  def membership_event_audiences!(id, added, removed) do
    %{num_rows: 1} =
      KilnCMS.Repo.query!(
        "UPDATE billing_membership_events SET audiences_added = $1, audiences_removed = $2 " <>
          "WHERE id = $3",
        [added, removed, dump(id)]
      )

    id
  end

  @doc """
  Set the stored `column` of row `id` in `table`, one of the atom columns of
  the AshOban-triggered resources (#3508) or a release item's `prior_state`
  (#4083), to `value` (default `unknown/0`),
  as a newer release that added a value would have written it. Returns `id`.
  """
  @spec triggered_column!(String.t(), Ecto.UUID.t(), String.t(), String.t()) :: Ecto.UUID.t()
  def triggered_column!(table, id, column, value \\ @unknown) do
    true = column in Map.fetch!(@triggered_columns, table)

    %{num_rows: 1} =
      KilnCMS.Repo.query!("UPDATE #{table} SET #{column} = $1 WHERE id = $2", [value, dump(id)])

    id
  end

  @doc "The columns `triggered_column!/4` writes, as `%{table => [column]}`."
  @spec triggered_columns() :: %{String.t() => [String.t()]}
  def triggered_columns, do: @triggered_columns

  @doc """
  A row as stored, read past every Ash type: a map of column name to raw
  value (uuids as 16-byte binaries).
  """
  @spec stored_row(String.t(), Ecto.UUID.t()) :: %{String.t() => term()}
  def stored_row(table, id)
      when table in ~w(security_events notifications api_keys field_definitions) or
             table in @audience_column_tables or is_map_key(@triggered_columns, table) do
    %{columns: columns, rows: [row]} =
      KilnCMS.Repo.query!("SELECT * FROM #{table} WHERE id = $1", [dump(id)])

    columns |> Enum.zip(row) |> Map.new()
  end

  defp dump(nil), do: nil
  defp dump(uuid), do: Ecto.UUID.dump!(uuid)
end
