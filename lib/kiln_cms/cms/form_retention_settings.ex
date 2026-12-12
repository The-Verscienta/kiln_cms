defmodule KilnCMS.CMS.FormRetentionSettings do
  @moduledoc """
  How long this site keeps form entries by default (#2265).

  `retention_days` is the number of days an entry is kept after it arrives;
  `nil`, or no row, keeps entries forever. A form's own
  `KilnCMS.CMS.Form.retention_days` overrides it: `0` keeps that form's entries
  forever whatever this says, and a number of days replaces it.

  Written by the site's admins. The retention prune reads it as
  `KilnCMS.SystemActor.new(:form_retention)`, which is admitted to `read`
  alone, so changing how long a site keeps visitor data stays an admin act.
  """
  # The shared one-row-per-org shape comes from `KilnCMS.CMS.OrgSettings`
  # (#1080). `system_actions:` admits exactly `read`, and only to the
  # retention prune's own subsystem: the `:forms` actor that records
  # submissions has no business with how long they are kept.
  use KilnCMS.CMS.OrgSettings,
    table: "form_retention_settings",
    accept: [:retention_days],
    read: :admin,
    admin_columns: [:retention_days, :updated_at],
    system_actions: [read: :form_retention]

  attributes do
    # Days after arrival; nil keeps entries forever. Up to ten years.
    attribute :retention_days, :integer,
      public?: true,
      constraints: [min: 1, max: 3650]
  end
end
