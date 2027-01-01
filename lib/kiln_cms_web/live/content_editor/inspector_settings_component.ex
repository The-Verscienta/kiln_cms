defmodule KilnCMSWeb.ContentEditor.InspectorSettingsComponent do
  @moduledoc """
  The inspector rail's Settings panel (#1311): assignment, document notes,
  releases, organization & relationships, accessibility, compliance, SEO &
  scheduling, internal links, similar content and Move to trash (#2137).
  Markup moved verbatim from `KilnCMSWeb.ContentEditorLive.render/1`. Custom
  fields are not here: they sit under the blocks
  (`KilnCMSWeb.ContentEditor.CustomFieldsPanel`).

  Two standing invariants ride along:

    * the panel stays mounted whichever tab is showing — visibility is CSS
      `hidden` keyed on `@inspector_tab`, never `:if` — so its form fields
      survive a submit while another tab is active;
    * nothing in here may introduce a `<form>`: this whole panel renders
      inside the page's own editor form, and the HTML parser silently drops a
      nested one. Inputs carry their own `phx-change` and buttons are plain
      `phx-click`, all untargeted so they land on the enclosing LiveView.
  """

  use KilnCMSWeb, :live_component

  import KilnCMSWeb.AccessibilityComponents, only: [a11y_findings: 1, a11y_grade_badge: 1]

  import KilnCMSWeb.ComplianceComponents,
    only: [compliance_findings: 1, compliance_grade_badge: 1]

  import KilnCMSWeb.SeoComponents, only: [seo_findings: 1, seo_grade_badge: 1]

  import KilnCMSWeb.ContentEditor.AdvisoryPanelComponents, only: [seo_suggestions: 1]
  import KilnCMSWeb.ContentEditor.InspectorComponents
  import KilnCMSWeb.ContentEditor.Shared

  alias KilnCMSWeb.ContentEditor.Localization
  alias KilnCMSWeb.ContentTrash

  @impl true
  def render(assigns) do
    # On a live or scheduled document the unpublish date is an unpublish
    # (#2134, `Checks.LiveOrScheduled`); see the embargo-end input below.
    assigns =
      assign(
        assigns,
        :unpublish_locked?,
        KilnCMS.CMS.Checks.LiveOrScheduled.live_or_scheduled?(assigns.record) and
          not assigns.may_schedule?
      )

    ~H"""
    <div
      class={["space-y-4", @inspector_tab != :settings && "hidden"]}
      {inspector_panel_attrs(:settings)}
    >
      <%!-- URL — first in Settings, and its own section rather than part of
              "SEO & scheduling": it is the setting a writer reaches for most
              (the line under the title links straight here), and that section
              sits below Accessibility and Compliance and runs a dozen fields
              long. Moved out of the canvas column so the title leads straight
              into the blocks; still inputs on the page's editor form. --%>
      <.inspector_section id="inspector-url" title={gettext("URL")}>
        <:aside>
          <span
            :if={url_error_field(@form)}
            class="inline-flex items-center gap-1 text-xs text-error"
          >
            <.icon name="hero-exclamation-circle" class="size-3.5" />
            {gettext("Needs attention")}
          </span>
        </:aside>
        <div
          class={["relative", lock_ring(@locked_fields, "slug")]}
          {takeover_attrs(@locked_fields, "slug")}
        >
          <.input
            field={@form[:slug]}
            label={gettext("Slug")}
            required
            readonly={field_locked?(@locked_fields, "slug")}
            {field_attrs("slug")}
          />
          <p class="mt-1 break-all text-xs text-base-content/70">
            {gettext("URL:")}
            <a
              :if={@record.state == :published}
              href={live_public_path(@form, @content_type)}
              target="_blank"
              rel="noopener"
              class="link font-mono"
            >
              {live_public_path(@form, @content_type)}
            </a>
            <span :if={@record.state != :published} class="font-mono">
              {live_public_path(@form, @content_type)}
            </span>
          </p>
          <%!-- Slug-scoped findings stay next to the field they concern
                  (#456); the full set lives in SEO & scheduling below. --%>
          <.seo_findings
            report={slug_report(@seo_report)}
            slug_customized?={@slug_customized?}
            class="mt-1"
          />
          <.field_cursors field="slug" cursors={@cursors} />
        </div>
        <div
          class={["relative", lock_ring(@locked_fields, "path_alias")]}
          {takeover_attrs(@locked_fields, "path_alias")}
        >
          <.input
            field={@form[:path_alias]}
            label={gettext("Path alias (optional)")}
            placeholder={gettext("e.g. /about/team")}
            readonly={field_locked?(@locked_fields, "path_alias")}
            {field_attrs("path_alias")}
          />
          <p class="mt-1 text-xs text-base-content/70">
            {gettext(
              "Leave blank to use the slug URL above. Set a nested address such as /about/team and the slug URL redirects (301) to it; changing it later leaves a redirect behind on published content."
            )}
          </p>
          <.field_cursors field="path_alias" cursors={@cursors} />
        </div>
        <%!-- The old addresses that still reach this record: a published
                slug or alias change leaves a 301 behind, and this is where
                the author sees it standing — and retires it, for the day
                the old URL should stop answering. Empty for a record that
                has never moved (most drafts), so the block is absent rather
                than an empty heading. Delete is a write on the target's
                behalf, hence `@may_write?` like every other write
                affordance here; the policy re-checks it. --%>
        <div :if={@redirects != []} id="slug-redirects" class="text-xs">
          <p class="text-base-content/70">{gettext("Redirects to this address")}</p>
          <ul class="mt-1 space-y-1">
            <li
              :for={redirect <- @redirects}
              id={"slug-redirect-#{redirect.id}"}
              class="flex flex-wrap items-center gap-x-2 gap-y-1"
            >
              <span class="break-all font-mono">{redirect.path}</span>
              <span aria-hidden="true" class="text-base-content/70">&rarr;</span>
              <span class="break-all font-mono text-base-content/70">
                {KilnCMS.CMS.Slugs.public_path_for(@content_type, @record)}
              </span>
              <span class="text-base-content/70">
                {gettext("since %{date}", date: redirect_since(redirect))}
              </span>
              <button
                :if={@may_write?}
                type="button"
                phx-click="delete_redirect"
                phx-value-id={redirect.id}
                data-confirm={gettext("Delete this redirect? The old URL will 404.")}
                data-confirm-action={gettext("Delete redirect")}
                data-confirm-danger
                aria-label={gettext("Delete redirect")}
                class="btn btn-sm btn-ghost text-base-content/70 hover:text-error"
              >
                {gettext("Delete")}
              </button>
            </li>
          </ul>
        </div>
      </.inspector_section>

      <.inspector_section title={gettext("Assignment")}>
        <.task_list
          tasks={@tasks}
          open?={@task_assign_open?}
          draft={@task_draft}
          assignable_users={@assignable_users}
          auto_complete_default={@auto_complete_default}
          can_assign?={@can_task?}
        />
      </.inspector_section>

      <.inspector_section title={gettext("Document notes")}>
        <.document_comment_panel comments={@comments} />
      </.inspector_section>

      <.inspector_section title={gettext("Release")}>
        <.release_panel
          item={@release_item}
          release={@release_of_item}
          releases={@releases}
          draft={@release_draft}
          live?={@record.state == :published}
          may_publish?={@may_schedule?}
        />
      </.inspector_section>

      <.inspector_section title={gettext("Organization & relationships")}>
        <%!-- Where the document SITS, which is a different axis from what it is
                ABOUT (category/tags below). Writes on change — a move is its own
                action, not a field on this form. See `KilnCMS.CMS.ContentTree`. --%>
        <.parent_field
          options={@parent_options}
          current_id={@record.parent_id}
          path={@parent_path}
          persisted?={not is_nil(@record.id)}
        />

        <.category_field
          form={@form}
          categories={@categories}
          can_create?={@can_create_category?}
          draft={@category_draft}
          error={@category_error}
          locked={Localization.locked?(@localization, {:attribute, :category_id})}
        />
        <Localization.localization_note
          localization={@localization}
          field={{:attribute, :category_id}}
          kind={@kind}
        />

        <.input
          :if={
            length(@audiences) > 1 or
              is_struct(@form[:audience].value, KilnCMS.Types.UnknownAtom)
          }
          field={@form[:audience]}
          type="select"
          label={gettext("Audience")}
          options={audience_options(@audiences, @form[:audience].value)}
        />

        <%!-- Shared-passphrase lock (#496). Plain inputs on the enclosing
                form, never a nested <form> — the settings rail's parser
                drops one silently.

                The current passphrase is never echoed back: only whether
                one is set. So a blank field means "leave it alone" and
                clearing needs the explicit checkbox, which is what
                `Changes.ApplyAccessPassword` reads. --%>
        <div class="space-y-2">
          <.input
            field={@form[:access_password]}
            type="password"
            value=""
            autocomplete="off"
            label={
              if content_locked?(@record),
                do: gettext("Replace passphrase"),
                else: gettext("Passphrase")
            }
            hint={
              gettext(
                "Anyone with this passphrase can read the published page. Weak protection, meant for convenience — use Audience for real access control."
              )
            }
          />
          <p :if={content_locked?(@record)} class="text-xs text-base-content/70">
            {gettext("A passphrase is set. Leave blank to keep it.")}
          </p>
          <.input
            :if={content_locked?(@record)}
            field={@form[:remove_access_password]}
            type="checkbox"
            label={gettext("Remove the passphrase")}
          />
        </div>

        <.tag_picker
          form={@form}
          tag_index={@tag_index}
          record={@record}
          open_sections={@tag_sections_open}
          tag_query={@tag_query}
          tags_capped?={length(@tags) >= @max_tags}
          tag_limit={@max_tags}
          can_create?={@can_create_tag?}
          locked={Localization.locked?(@localization, {:relationship, :tags})}
        />
        <Localization.localization_note
          localization={@localization}
          field={{:relationship, :tags}}
          kind={@kind}
        />

        <.featured_image_field
          form={@form}
          media={@media}
          featured_media={@featured_media}
          locked={Localization.locked?(@localization, {:attribute, :featured_image_id})}
        />
        <Localization.localization_note
          localization={@localization}
          field={{:attribute, :featured_image_id}}
          kind={@kind}
        />

        <%!-- Related content (#2025): the reference picker (R9) over this
              record's own type — search, reorder, open, remove — posting
              `related_<type>_ids` in the editor's order. Picks reach the
              editor LiveView like a reference field's; the record itself
              is never offered. --%>
        <div id="related-content">
          <.live_component
            module={KilnCMSWeb.ContentEditor.ReferencePicker}
            id="related-content-picker"
            definition={@related_definition}
            name={@form[@related_field].name}
            value={
              @form
              |> selected_ids(@related_field, current_ids(@related_current))
              |> Enum.reject(&(&1 in [nil, ""]))
              |> Enum.map(&to_string/1)
            }
            errors={Enum.map(@form[@related_field].errors, &translate_error/1)}
            locked={!@may_write? or Localization.locked?(@localization, {:relationship, :related})}
            exclude={[@record.id]}
            actor={@actor}
            tenant={@tenant}
          />
          <Localization.localization_note
            localization={@localization}
            field={{:relationship, :related}}
            kind={@kind}
          />
          <%!-- Related content is one type only. A link to another type
                is a reference field's job (R2), so say where that is set
                up rather than offer a second, cross-type list here. --%>
          <p id="related-content-hint" class="mt-1.5 text-xs text-base-content/70">
            {gettext(
              "To link content of other types, use a reference field that links to several types."
            )}
            <.link :if={@related_fields_href} navigate={@related_fields_href} class="link">
              {gettext("Set one up in Fields")}
            </.link>
          </p>
        </div>

        <.backlinks backlinks={@backlinks} count={@backlink_count} />
      </.inspector_section>

      <%!-- Accessibility (#495) sits in its own section rather than
              under SEO, because it is a different question with a
              different audience — and because a finding buried three
              sections into "SEO & scheduling" is one an author fixing
              accessibility will never look for. Same checks underneath;
              see `Kiln.Advisory`. --%>
      <.inspector_section id="inspector-accessibility" title={gettext("Accessibility")}>
        <:aside>
          <.a11y_grade_badge report={@a11y_report} />
        </:aside>
        <%!-- Advisory only — nothing here ever blocks a save. The
                hard gate on alt text is `Validations.MediaAltText`
                (#403), which is a separate, opt-in policy. --%>
        <.a11y_findings
          :if={@a11y_report.findings != []}
          report={@a11y_report}
          class="rounded border border-base-content/10 bg-base-200/40 p-2"
        />
        <p :if={@a11y_report.findings == []} class="text-xs text-base-content/70">
          {ngettext(
            "No accessibility issues found in %{count} applicable check.",
            "No accessibility issues found in %{count} applicable checks.",
            @a11y_report.total,
            count: @a11y_report.total
          )}
        </p>
      </.inspector_section>

      <%!-- Compliance (#377). Rendered only when there is something to
              say: with claim checking off both checks report `:n_a`, so
              `total` is 0 and the section never appears — an install
              that never asked for a claims panel doesn't grow one. --%>
      <.inspector_section
        :if={@compliance_report.total > 0}
        id="inspector-compliance"
        title={gettext("Compliance")}
      >
        <:aside>
          <.compliance_grade_badge report={@compliance_report} />
        </:aside>
        <%!-- Advisory only. The hard gate is
                `Validations.ComplianceClaims`, which is separate and
                opt-in on top of this — see `KilnCMS.Compliance`. --%>
        <.compliance_findings
          :if={@compliance_report.findings != []}
          report={@compliance_report}
          class="rounded border border-base-content/10 bg-base-200/40 p-2"
        />
        <p :if={@compliance_report.findings == []} class="text-xs text-base-content/70">
          {ngettext(
            "No claim issues found in %{count} applicable check.",
            "No claim issues found in %{count} applicable checks.",
            @compliance_report.total,
            count: @compliance_report.total
          )}
        </p>
      </.inspector_section>

      <.inspector_section title={gettext("SEO & scheduling")}>
        <:aside>
          <.seo_grade_badge report={@seo_report} />
        </:aside>
        <%!-- Advisory only — nothing here ever blocks a save (#476). --%>
        <.seo_findings
          :if={@seo_report.findings != []}
          report={@seo_report}
          slug_customized?={@slug_customized?}
          class="rounded border border-base-content/10 bg-base-200/40 p-2"
        />
        <div :if={@seo_enabled? and @may_write? and @may_suggest_seo?}>
          <%!-- Gated on write access, not just the feature flag (#550):
                  a read-only viewer must not see a control that would bill
                  the org for a record they cannot edit. The server handler
                  re-checks; this only keeps the affordance honest.
                  `@may_suggest_seo?` adds the per-field grant (#868) —
                  `@may_write?` is `Ash.can?`, which cannot see a change,
                  so a field-granted editor was offered a billed run whose
                  result the save would then reject field by field. --%>
          <%!-- `type="button"` is mandatory: this sits inside the main
                  <.form>, so the default type would submit it. --%>
          <button
            type="button"
            phx-click="seo_suggest"
            disabled={@seo_drafting? or @conflict}
            class="btn btn-sm btn-default"
          >
            {gettext("Suggest with AI")}
            <.icon
              :if={@seo_drafting?}
              name="hero-arrow-path"
              class="ml-1 size-3 motion-safe:animate-spin"
            />
          </button>
          <%!-- Standing, non-dismissible: the operator chose a
                  third-party provider, the editor clicking didn't. --%>
          <p :if={@seo_egress?} class="mt-1 text-xs text-warning">
            {gettext(
              "Suggestions are generated by %{provider}. This page's title, excerpt and text are sent to that provider.",
              provider: @seo_provider
            )}
          </p>
          <.seo_suggestions
            draft={@seo_drafts}
            fields={suggested_fields(@seo_drafts)}
            dismissed={@seo_dismissed}
            locked_fields={@locked_fields}
          />
        </div>
        <div
          class={["relative", lock_ring(@locked_fields, "seo_title")]}
          {takeover_attrs(@locked_fields, "seo_title")}
        >
          <.input
            field={@form[:seo_title]}
            label={gettext("SEO title")}
            hint={
              gettext(
                "Overrides the title in search results and browser tabs. Falls back to the title."
              )
            }
            readonly={
              field_locked?(@locked_fields, "seo_title") or
                Localization.locked?(@localization, {:attribute, :seo_title})
            }
            {localized_placeholder(@localization, :seo_title)}
            {field_attrs("seo_title")}
          />
          <Localization.localization_note
            localization={@localization}
            field={{:attribute, :seo_title}}
            kind={@kind}
            inherited={Localization.inherited(@localization, {:attribute, :seo_title})}
          />
          <.field_cursors field="seo_title" cursors={@cursors} />
        </div>
        <div
          class={["relative", lock_ring(@locked_fields, "seo_description")]}
          {takeover_attrs(@locked_fields, "seo_description")}
        >
          <.input
            field={@form[:seo_description]}
            type="textarea"
            label={gettext("SEO description")}
            hint={
              gettext(
                "The snippet shown under the title in search results (aim for ~155 characters)."
              )
            }
            readonly={
              field_locked?(@locked_fields, "seo_description") or
                Localization.locked?(@localization, {:attribute, :seo_description})
            }
            {localized_placeholder(@localization, :seo_description)}
            {field_attrs("seo_description")}
          />
          <Localization.localization_note
            localization={@localization}
            field={{:attribute, :seo_description}}
            kind={@kind}
            inherited={Localization.inherited(@localization, {:attribute, :seo_description})}
          />
          <.field_cursors field="seo_description" cursors={@cursors} />
        </div>
        <div
          class={["relative", lock_ring(@locked_fields, "seo_keywords")]}
          {takeover_attrs(@locked_fields, "seo_keywords")}
        >
          <.input
            field={@form[:seo_keywords]}
            label={gettext("SEO keywords")}
            readonly={
              field_locked?(@locked_fields, "seo_keywords") or
                Localization.locked?(@localization, {:attribute, :seo_keywords})
            }
            {localized_placeholder(@localization, :seo_keywords)}
            {field_attrs("seo_keywords")}
          />
          <Localization.localization_note
            localization={@localization}
            field={{:attribute, :seo_keywords}}
            kind={@kind}
            inherited={Localization.inherited(@localization, {:attribute, :seo_keywords})}
          />
          <p class="mt-1 text-xs text-base-content/70">
            {gettext("Comma-separated; the first keyphrase drives the auto-derived slug.")}
          </p>
          <.field_cursors field="seo_keywords" cursors={@cursors} />
        </div>
        <div
          class={["relative", lock_ring(@locked_fields, "seo_image")]}
          {takeover_attrs(@locked_fields, "seo_image")}
        >
          <.input
            field={@form[:seo_image]}
            label={gettext("Social image")}
            hint={gettext("Image shown when this page is shared on social media.")}
            readonly={
              field_locked?(@locked_fields, "seo_image") or
                Localization.locked?(@localization, {:attribute, :seo_image})
            }
            {localized_placeholder(@localization, :seo_image)}
            {field_attrs("seo_image")}
          />
          <Localization.localization_note
            localization={@localization}
            field={{:attribute, :seo_image}}
            kind={@kind}
            inherited={Localization.inherited(@localization, {:attribute, :seo_image})}
          />
          <%!-- The URL box stays for off-site absolute URLs; these
                  shortcuts cover the common cases (#476). --%>
          <div class="mt-1 flex flex-wrap items-center gap-2">
            <button
              type="button"
              phx-click="open_seo_image_picker"
              disabled={field_locked?(@locked_fields, "seo_image")}
              class="btn btn-sm btn-default"
            >
              {gettext("Choose from library")}
            </button>
            <button
              :if={@form[:featured_image_id].value not in [nil, ""]}
              type="button"
              phx-click="use_featured_image"
              disabled={field_locked?(@locked_fields, "seo_image")}
              class="btn btn-sm btn-default"
            >
              {gettext("Use featured image")}
            </button>
            <button
              :if={@form[:seo_image].value not in [nil, ""]}
              type="button"
              phx-click="clear_seo_image"
              disabled={field_locked?(@locked_fields, "seo_image")}
              class="text-sm text-base-content/70 hover:text-error"
            >
              {gettext("Remove")}
            </button>
          </div>
          <.field_cursors field="seo_image" cursors={@cursors} />
        </div>
        <.social_card form={@form} media={@media} current_org={@current_org} />
        <div
          class={["relative", lock_ring(@locked_fields, "canonical_url")]}
          {takeover_attrs(@locked_fields, "canonical_url")}
        >
          <.input
            field={@form[:canonical_url]}
            label={gettext("Canonical URL")}
            hint={
              gettext("The preferred URL, if this content is reachable at more than one address.")
            }
            readonly={field_locked?(@locked_fields, "canonical_url")}
            {field_attrs("canonical_url")}
          />
          <.field_cursors field="canonical_url" cursors={@cursors} />
        </div>
        <div class="space-y-1">
          <div
            :for={{field, name, label} <- robots_fields()}
            class={["relative", lock_ring(@locked_fields, field)]}
            {takeover_attrs(@locked_fields, field)}
          >
            <.input
              field={@form[name]}
              type="checkbox"
              label={label}
              disabled={field_locked?(@locked_fields, field)}
              {field_attrs(field)}
            />
            <.field_cursors field={field} cursors={@cursors} />
          </div>
          <p class="text-xs text-base-content/70">
            {gettext(
              "Tells search engines not to list this page, or not to follow its links. If the page is already published, the change goes live when you publish."
            )}
          </p>
        </div>
        <.input field={@form[:locale]} label={gettext("Locale")} />
        <%!-- The visible input edits local wall-clock time; the hidden
                input carries the UTC instant (UtcDatetimeInput hook).
                Keyed on its own dates_version so a conflict reload, a
                restore or a peer's new date remounts it from the fresh form.
                A reconnect starts that count again, so there the hook compares
                the saved date with the one it knew (assets/js/utc_datetime.js). --%>
        <div
          id={"scheduled-at-v#{@dates_version.scheduled_at}"}
          data-form-nonce={@form_nonce}
          data-saved-value={to_string(@record.scheduled_at)}
          phx-hook="UtcDatetimeInput"
          phx-update="ignore"
        >
          <label
            for={"scheduled-at-local-v#{@dates_version.scheduled_at}"}
            class="mb-1 block text-sm font-medium"
          >
            {gettext("Scheduled publish at")}
          </label>
          <input
            type="datetime-local"
            id={"scheduled-at-local-v#{@dates_version.scheduled_at}"}
            data-local-input
            data-caret-field={@form[:scheduled_at].name}
            class="field-input"
            disabled={not @may_schedule?}
          />
          <%!-- A publish date is a publish (the content policy gates
                `scheduled_at` like Publish). The hidden input below still
                carries the current value, so a save from here leaves it
                untouched rather than tripping that policy. --%>
          <p :if={not @may_schedule?} class="mt-1 text-xs text-base-content/70">
            {gettext("Publishing needs an admin on this site, so an admin sets the publish date.")}
          </p>
          <input
            type="hidden"
            name={@form[:scheduled_at].name}
            value={@form[:scheduled_at].value && to_string(@form[:scheduled_at].value)}
            data-utc-input
          />
          <p class="mt-1 text-xs text-base-content/70">
            {gettext("Shown in your local timezone; stored as UTC.")}
          </p>
        </div>
        <%!-- A proposed publish date (#1812): what someone who may not set
                the publish date asks for instead. It publishes nothing; an
                admin turns it into the publish date. Same local/UTC pair as
                above. Only while the document is unpublished — a proposal
                for something already live answers nothing. --%>
        <div
          :if={not @may_schedule? and @record.state in [:draft, :in_review]}
          id={"proposed-publish-at-v#{@dates_version.proposed_publish_at}"}
          data-form-nonce={@form_nonce}
          data-saved-value={to_string(@record.proposed_publish_at)}
          phx-hook="UtcDatetimeInput"
          phx-update="ignore"
        >
          <label
            for={"proposed-publish-at-local-v#{@dates_version.proposed_publish_at}"}
            class="mb-1 block text-sm font-medium"
          >
            {gettext("Proposed publish date")}
          </label>
          <input
            type="datetime-local"
            id={"proposed-publish-at-local-v#{@dates_version.proposed_publish_at}"}
            data-local-input
            data-caret-field={@form[:proposed_publish_at].name}
            class="field-input"
          />
          <input
            type="hidden"
            name={@form[:proposed_publish_at].name}
            value={@form[:proposed_publish_at].value && to_string(@form[:proposed_publish_at].value)}
            data-utc-input
          />
          <p class="mt-1 text-xs text-base-content/70">
            {gettext("An admin confirms the date. Nothing is published until then.")}
          </p>
        </div>
        <div
          :if={@may_schedule? and @record.proposed_publish_at}
          id="proposed-publish-at-note"
          class="rounded-md border border-dashed border-warning/70 bg-warning/10 p-2 text-sm"
        >
          <p>
            {gettext("Proposed for %{date} UTC.",
              date: Calendar.strftime(@record.proposed_publish_at, "%-d %B %Y, %H:%M")
            )}
          </p>
          <%!-- Fills the publish date above with the proposal; Save makes it
                the schedule (and clears the proposal). Through the form rather
                than a direct write, so nothing unsaved is lost. --%>
          <button
            type="button"
            id="use-proposed-publish-at"
            class="btn btn-sm btn-default mt-2"
            phx-click={
              JS.dispatch("kiln:set-utc",
                to: "#scheduled-at-v#{@dates_version.scheduled_at}",
                detail: %{value: DateTime.to_iso8601(@record.proposed_publish_at)}
              )
            }
          >
            {gettext("Use this date")}
          </button>
        </div>
        <%!-- The embargo end — same local/UTC input pair as above. On a live
                document the date is an unpublish (the content policy gates
                `unpublish_at` there like Unpublish, #2134), so it locks for
                someone who may not publish; the hidden input still carries the
                current value, so a save leaves it untouched. On a draft it
                does nothing until a publisher publishes, so it stays open. The
                lock is in the wrapper's id because `phx-update="ignore"` would
                otherwise keep a stale `disabled` once the record goes live. In
                the input's as well: under the same id the patch would move the
                old one over, and half a date in it would go unnoticed. --%>
        <div
          id={"unpublish-at-v#{@dates_version.unpublish_at}#{if @unpublish_locked?, do: "-locked"}"}
          data-form-nonce={@form_nonce}
          data-saved-value={to_string(@record.unpublish_at)}
          phx-hook="UtcDatetimeInput"
          phx-update="ignore"
        >
          <label
            for={"unpublish-at-local-v#{@dates_version.unpublish_at}#{if @unpublish_locked?, do: "-locked"}"}
            class="mb-1 block text-sm font-medium"
          >
            {gettext("Scheduled unpublish at")}
          </label>
          <input
            type="datetime-local"
            id={"unpublish-at-local-v#{@dates_version.unpublish_at}#{if @unpublish_locked?, do: "-locked"}"}
            data-local-input
            data-caret-field={@form[:unpublish_at].name}
            class="field-input"
            disabled={@unpublish_locked?}
          />
          <p :if={@unpublish_locked?} class="mt-1 text-xs text-base-content/70">
            {gettext(
              "Unpublishing needs an admin on this site, so an admin sets the unpublish date of a live or scheduled page."
            )}
          </p>
          <input
            type="hidden"
            name={@form[:unpublish_at].name}
            value={@form[:unpublish_at].value && to_string(@form[:unpublish_at].value)}
            data-utc-input
          />
          <p class="mt-1 text-xs text-base-content/70">
            {gettext("Published content is taken back to draft at this time.")}
          </p>
        </div>
      </.inspector_section>

      <%!-- Internal links (#377). Loaded on an explicit click, never on
              mount: it costs a vector query plus a read per neighbour, and
              inspector sections are always expanded, so there is no "first
              open" to hang lazy loading off.

              `:if={@may_write?}` matches the SEO panel above and the
              Similar content section below — every control in the rail
              that spends work on a click is offered only to someone who
              could act on the result. --%>
      <.inspector_section :if={@may_write?} title={gettext("Internal links")}>
        <p class="text-xs text-base-content/70">
          {gettext("Related pages worth linking to from this one.")}
        </p>

        <p :if={@seo_links == []} class="text-xs text-base-content/70">
          {link_empty_reason(@record)}
        </p>

        <ul :if={@seo_links not in [nil, []]} class="space-y-1.5">
          <li
            :for={link <- @seo_links}
            class="rounded border border-base-content/10 bg-base-200/40 p-2"
          >
            <p class="text-xs font-medium">{link.title || link.slug}</p>
            <div class="mt-0.5 flex items-center gap-2">
              <code class="min-w-0 flex-1 truncate text-xs text-base-content/70">
                {link.path}
              </code>
              <%!-- Copy, not insert: mutating the block tree server-side
                      would fight the TipTap/Y.Doc editor. --%>
              <button
                type="button"
                id={"seo-link-copy-#{link.id}"}
                phx-hook="Clipboard"
                data-clipboard-text={link.path}
                aria-label={gettext("Copy link to %{title}", title: link.title || link.slug)}
                class="btn-link shrink-0 text-xs underline"
              >
                {gettext("Copy")}
              </button>
            </div>
          </li>
        </ul>

        <button
          type="button"
          phx-click="seo_links_refresh"
          disabled={@seo_links_loading?}
          class="btn btn-sm btn-default"
        >
          {if @seo_links == nil,
            do: gettext("Find related pages"),
            else: gettext("Refresh")}
          <.icon
            :if={@seo_links_loading?}
            name="hero-arrow-path"
            class="ml-1 size-3 motion-safe:animate-spin"
          />
        </button>
      </.inspector_section>

      <%!-- Content intelligence (#339). Same click-to-load contract as
              Internal links above, and deliberately the section below it:
              all three read the same embeddings, and an author who has
              just paid for one query is the one most likely to want the
              others. No `<form>` here — the Settings rail is already
              inside `id="page-editor"`'s form, and a nested one is
              dropped by the HTML parser.

              `:if={@may_write?}` for the reason the SEO panel above
              carries it (#550): everything in here either bills an
              embedding or ticks a tag, and neither is something a
              read-only reviewer should be offered. The handlers refuse
              server-side too — this only stops showing a control that
              would be declined. --%>
      <.inspector_section :if={@may_write?} title={gettext("Similar content")}>
        <p class="text-xs text-base-content/70">
          {gettext("Near-duplicates of this page, and tags its content suggests.")}
        </p>

        <p
          :if={@intel_duplicates == [] and @intel_tags == []}
          class="text-xs text-base-content/70"
        >
          {intel_empty_reason(@record)}
        </p>

        <div :if={@intel_duplicates not in [nil, []]} class="space-y-1.5">
          <%!-- `-ink`, not `text-warning` — the accents are tuned to
                  carry white on a solid fill and only reach ~2-4:1 as
                  text on a light surface (the standing rule from #543). --%>
          <h4 class="text-xs font-medium text-warning-ink">
            {ngettext(
              "%{count} possible duplicate",
              "%{count} possible duplicates",
              length(@intel_duplicates)
            )}
          </h4>

          <ul class="space-y-1.5">
            <li
              :for={dup <- @intel_duplicates}
              class="rounded border border-warning/40 bg-warning/10 p-2"
            >
              <p class="text-xs font-medium text-warning-ink">{dup.title || dup.slug}</p>
              <%!-- Opens in a new tab: this is a *different* document,
                      and navigating away would abandon unsaved edits. --%>
              <a
                href={~p"/editor/content/#{dup.type}/#{dup.id}"}
                target="_blank"
                rel="noopener noreferrer"
                class="text-xs text-warning-ink underline"
              >
                {gettext("Open %{type}", type: dup.type)} &nearr;
                <span class="sr-only">{gettext("(opens in a new tab)")}</span>
              </a>
            </li>
          </ul>
        </div>

        <div :if={@intel_tags not in [nil, []]} class="space-y-1.5">
          <h4 class="text-xs font-medium">{gettext("Suggested tags")}</h4>

          <div class="flex flex-wrap gap-1.5">
            <%!-- Ticks the tag in the picker above rather than writing
                    to the record: it saves with everything else, and
                    unticking the checkbox undoes it. --%>
            <button
              :for={suggestion <- @intel_tags}
              type="button"
              phx-click="intel_add_tag"
              phx-value-id={suggestion.tag.id}
              class="inline-flex items-center gap-1 rounded border border-base-content/20 px-2 py-1 text-xs hover:bg-base-200"
            >
              <.icon name="hero-plus" class="size-3" />
              {suggestion.tag.name}
            </button>
          </div>
        </div>

        <%!-- The ranking only covers tags with a vector; the rest are
                indexed a budget window's room at a time
                (`Related.suggest_tags_partial/2`), so say the list is
                partial rather than let it read as the whole taxonomy. --%>
        <p
          :if={@intel_tags != nil and @intel_tags_unindexed > 0}
          id="intel-tags-unindexed"
          class="text-xs text-base-content/70"
        >
          {ngettext(
            "Ranked over indexed tags only; %{count} tag not indexed yet — it fills in on a later run.",
            "Ranked over indexed tags only; %{count} tags not indexed yet — they fill in a batch at a time.",
            @intel_tags_unindexed
          )}
        </p>

        <button
          type="button"
          phx-click="content_intel_refresh"
          disabled={@intel_loading?}
          class="btn btn-sm btn-default"
        >
          {if @intel_duplicates == nil,
            do: gettext("Analyze content"),
            else: gettext("Refresh")}
          <.icon
            :if={@intel_loading?}
            name="hero-arrow-path"
            class="ml-1 size-3 motion-safe:animate-spin"
          />
        </button>
      </.inspector_section>

      <%!-- Move to trash (#2137) — last, after everything that edits the
              document. Drawn only for someone the destroy policy allows;
              `move_to_trash` asks the policy again. `type="button"` matters:
              this panel renders inside the editor's form. The Restore from
              Trash link (#2336) is a link, not a button, for the same reason,
              and needs the restore policy too (`@may_open_trash?`); it sits
              inside this section, so someone who may restore but not trash
              never sees it. --%>
      <.inspector_section :if={@may_trash?} id="inspector-trash" title={gettext("Trash")}>
        <p class="text-xs text-base-content/70">{ContentTrash.explanation(@record)}</p>
        <button
          id="inspector-move-to-trash"
          type="button"
          phx-click="move_to_trash"
          data-confirm={ContentTrash.confirm(@record)}
          data-confirm-action={gettext("Move to trash")}
          data-confirm-danger
          class="btn btn-sm btn-danger"
        >
          <.icon name="hero-trash" class="size-4" />
          {gettext("Move to trash")}
        </button>
        <.link
          :if={@may_open_trash?}
          id="inspector-open-trash"
          navigate={~p"/editor/trash"}
          class="btn-link text-xs"
        >
          {gettext("Restore from Trash")}
        </.link>
      </.inspector_section>
    </div>
    """
  end

  # The two robots flags (#2256): form field, attribute, label. Literal atoms
  # so nothing is minted from a string.
  defp robots_fields do
    [
      {"noindex", :noindex, gettext("Hide from search engines")},
      {"nofollow", :nofollow, gettext("Do not follow links")}
    ]
  end

  # The slug-scoped slice of the SEO report (#456 is the inline slice of #476) —
  # the same findings, filtered to the field the slug input is responsible for,
  # so the hints stay next to the thing they describe.
  defp slug_report(report),
    do: %{report | findings: Enum.filter(report.findings, &(&1.field == :slug))}

  # The day a redirect was recorded — its `inserted_at`, not `updated_at`: the
  # `[:path, :locale]` upsert refreshes the latter whenever another record
  # vacates the same path, and "since" is what the editor is asking.
  defp redirect_since(%{inserted_at: %DateTime{} = at}), do: Calendar.strftime(at, "%Y-%m-%d")
  defp redirect_since(_redirect), do: "—"

  attr :backlinks, :list, required: true
  attr :count, :integer, required: true

  # "What links here" (#1594): every record whose links point at this one —
  # curated related content and `:reference` custom fields — from the
  # `ContentLink` edges, as the viewing editor may see them. Absent when
  # nothing links here, like the redirect list.
  defp backlinks(assigns) do
    ~H"""
    <div :if={@backlinks != []} id="backlinks" class="text-xs">
      <p class="text-base-content/70">
        {ngettext(
          "Linked from %{count} record",
          "Linked from %{count} records",
          @count,
          count: @count
        )}
      </p>
      <ul class="mt-1 space-y-1">
        <li
          :for={link <- @backlinks}
          id={"backlink-#{link.id}-#{link.field || link.kind}"}
          class="flex flex-wrap items-center gap-x-2 gap-y-1"
        >
          <.link
            navigate={~p"/editor/content/#{link.editor_type}/#{link.id}"}
            class="link break-all"
          >
            {link.title}
          </.link>
          <span class="text-base-content/70">{backlink_via(link)}</span>
          <span
            :if={link.state != :published}
            class="rounded bg-base-content/10 px-1.5 py-0.5 text-base-content/70"
          >
            {gettext("not published")}
          </span>
        </li>
      </ul>
      <p :if={@count > length(@backlinks)} class="mt-1 text-base-content/70">
        {gettext("and %{count} more", count: @count - length(@backlinks))}
      </p>
    </div>
    """
  end

  defp backlink_via(%{field: field}) when is_binary(field),
    do: gettext("via %{field}", field: field)

  defp backlink_via(%{kind: :related}), do: gettext("as related content")
  defp backlink_via(%{kind: kind}), do: gettext("as %{kind}", kind: kind)

  # An empty `:fallback` field shows what it will inherit (#1327); the social
  # image keeps its example path when there is nothing to inherit.
  defp localized_placeholder(localization, field) do
    case {Localization.placeholder(localization, {:attribute, field}), field} do
      {nil, :seo_image} -> [placeholder: "/uploads/cover.jpg"]
      {nil, _field} -> []
      {text, _field} -> [placeholder: text]
    end
  end

  # The configured audiences, plus the stored one by its text when this
  # release doesn't know it (#3508). Without it the browser would show the
  # first option, `public`, as chosen, and the next save would write that.
  defp audience_options(audiences, %KilnCMS.Types.UnknownAtom{value: value}),
    do: audiences ++ [{value, value}]

  defp audience_options(audiences, value) when is_binary(value) do
    if Enum.any?(audiences, fn {_label, known} -> to_string(known) == value end),
      do: audiences,
      else: audiences ++ [{value, value}]
  end

  defp audience_options(audiences, _value), do: audiences
end
