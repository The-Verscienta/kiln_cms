defmodule KilnCMSWeb.FormBuilderLive do
  @moduledoc """
  The visual form builder (`/editor/forms/:id`, admin-only): a field palette,
  a live canvas rendering the exact public-form markup
  (`BlockComponents.public_form_field/1`), and an options panel for editing the
  selected field in place — the WPForms/Formidable builder model
  (see `docs/form-builder-plan.md`, phase 1).

  Fields are added from the palette, reordered by drag (the shared `Sortable`
  hook persists `position`), and edited live via the options panel, which
  also builds a field's conditional logic (#2262, `KilnCMSWeb.FormConditionsBuilder`).
  A field whose type this release doesn't know (a newer release's) is left
  off the canvas; its name stays taken. Form-level
  settings live in tabs alongside the canvas: General, Notifications,
  Confirmations, Embed, and Entries (recent submissions).
  """
  use KilnCMSWeb, :live_view

  @behaviour KilnCMSWeb.RoleExpiry

  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Conditions
  alias KilnCMS.CMS.Errors.FormEntryLimit
  alias KilnCMS.CMS.FormField
  alias KilnCMS.CMS.Validations.AutoresponderFieldInUse
  alias KilnCMS.CMS.Validations.FormFieldConfig
  alias KilnCMS.Forms.Autoresponder
  alias KilnCMS.Forms.Availability
  alias KilnCMS.Forms.DateLimits
  alias KilnCMS.Forms.EmbedPolicy
  alias KilnCMS.Forms.FieldOrder
  alias KilnCMS.Forms.Logic
  alias KilnCMS.Forms.NotificationContents
  alias KilnCMS.Forms.Redirect
  alias KilnCMS.Forms.Retention
  alias KilnCMS.Forms.RetentionWorker
  alias KilnCMS.Forms.Uploads
  alias KilnCMSWeb.BackupComponents
  alias KilnCMSWeb.FormConditionsBuilder
  alias KilnCMSWeb.FormEntryFiles
  alias KilnCMSWeb.FormRedirectMessages
  alias KilnCMSWeb.FormRetentionOptions

  import KilnCMSWeb.BlockComponents, only: [public_form_field: 1, field_width_class: 1]

  @tabs %{
    "fields" => :fields,
    "general" => :general,
    "notifications" => :notifications,
    "confirmations" => :confirmations,
    "embed" => :embed,
    "entries" => :entries
  }

  # Which settings tab each `form[<key>]` input is on (#3590): the tab bar
  # marks a tab holding unsaved text, and a refused save names its fields
  # next to that tab's Save.
  @draft_tabs %{
    "name" => :general,
    "slug" => :general,
    "description" => :general,
    "submit_label" => :general,
    "active" => :general,
    "time_zone" => :general,
    "challenge" => :general,
    "opens_at" => :general,
    "closes_at" => :general,
    "max_entries" => :general,
    "max_entries_per_email" => :general,
    "closed_message" => :general,
    "retention_days" => :general,
    "notify_email" => :notifications,
    "notify_contents" => :notifications,
    "success_message" => :confirmations,
    "redirect_url" => :confirmations,
    "autoresponder_enabled" => :confirmations,
    "autoresponder_subject" => :confirmations,
    "autoresponder_body" => :confirmations,
    "embed_mode" => :embed,
    "embed_origins" => :embed
  }

  # The options panel's inputs (`field[<key>]`) and the attribute each edits.
  # A change event saves only the input it names (`_target`), so one refused
  # value never blocks edits to the others (#2139).
  @field_keys %{
    "label" => :label,
    "name" => :name,
    "field_type" => :field_type,
    "width" => :width,
    "required" => :required,
    "options" => :options,
    "placeholder" => :placeholder,
    "default_value" => :default_value,
    "help_text" => :help_text,
    "min_value" => :min_value,
    "max_value" => :max_value,
    "step" => :step,
    "no_past" => :no_past,
    "earliest_date" => :earliest_date,
    "latest_date" => :latest_date,
    "earliest_time" => :earliest_time,
    "latest_time" => :latest_time,
    "slot_minutes" => :slot_minutes
  }

  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    actor = socket.assigns.current_user

    case CMS.get_form(id, actor: actor, tenant: socket.assigns.current_org) do
      {:ok, form} ->
        {:ok,
         socket
         |> assign(:actor, actor)
         |> assign(:form, form)
         |> assign(:page_title, form.name)
         |> assign(:tab, :fields)
         |> select_field(nil)
         |> assign(:submissions, [])
         # The files of the entries on screen (#2263), by entry and by the
         # field name each was sent under; empty for anyone but a site admin.
         |> assign(:entry_files, %{})
         # Opened on Entries by a link, before the socket has loaded them.
         |> assign(:entries_pending, false)
         # The entries `max_entries` counts (#2264), read with the Entries tab
         # when the form has a limit; nil otherwise.
         |> assign(:accepted_count, nil)
         # The site's retention default (#2265): `{:ok, days}` (nil = forever)
         # or `:error`, for the General tab's choice and the Entries tab's
         # deletion dates.
         |> assign(:site_retention, site_retention(actor, socket.assigns.current_org))
         # Whether this server runs the daily deletion job (#3813): with
         # `KILN_FORM_RETENTION_CRON=false` nothing is deleted, so no entry
         # shows a "Deleted on" date it will not keep.
         |> assign(:retention_job_on, RetentionWorker.enabled?())
         # Entries moderation (#477): nil = every status; a submission id set
         # for the bulk mark actions, cleared on every filter change or reload
         # so a stale selection can't act on rows no longer in view.
         |> assign(:status_filter, nil)
         |> assign(:selected_submissions, MapSet.new())
         # What the admin has typed into the settings tabs and not saved yet,
         # by param key, as typed (#3552). Inputs render it in place of the
         # stored value, so a re-render (dismissing a message, switching tabs,
         # a refused save, #648, #2264) never puts the stored value back, and
         # the next save never writes the stored value over what was typed.
         |> assign(:form_draft, %{})
         # For each drafted key, the stored value it was typed over (#3590).
         # A save refuses a key whose stored value has moved on since, rather
         # than write over another admin's change unseen.
         |> assign(:draft_base, %{})
         # A save refused that way, by tab: the message shown by its Save.
         |> assign(:draft_conflicts, %{})
         # Why the Confirmations tab's redirect was refused (#2264).
         |> assign(:redirect_error, nil)
         # Bumped when a reorder is refused (#2717): the canvas is keyed on it,
         # so the dragged, unsaved order the browser already shows is replaced
         # by the saved one. See `refuse_order/2`.
         |> assign(:canvas_rev, 0)
         # Entries held because their check was solved on a host this
         # deployment doesn't serve (#2503), counted with the Entries tab.
         |> assign(:held_wrong_host, 0)
         |> assign_challenge()
         |> assign_embed_policy(form)
         |> assign_redirect_status(form)
         |> reload_fields()
         |> open_tab(params["tab"])}

      {:error, _error} ->
        {:ok,
         socket
         |> put_flash(:error, gettext("That form doesn't exist."))
         |> push_navigate(to: ~p"/editor/forms")}
    end
  end

  # `?tab=entries`: a notification mail without the answers links here
  # (#3826). Entries are loaded only once the socket is connected, so the
  # page's first HTML, which a browser may keep on disk, never holds what
  # visitors submitted.
  defp open_tab(socket, tab) do
    case Map.get(@tabs, tab, :fields) do
      :entries ->
        socket = socket |> assign(:tab, :entries) |> assign(:entries_pending, true)
        if connected?(socket), do: reload_submissions(socket), else: socket

      tab ->
        assign(socket, :tab, tab)
    end
  end

  # A platform role has ended for someone who is still an admin of this site
  # (`KilnCMSWeb.RoleExpiry`; without that the page leaves). It stays open rather
  # than joining again because what is typed into the tabs not on screen is held
  # by this process alone (`@form_draft`). Nothing here is drawn for a platform
  # admin alone.
  @impl KilnCMSWeb.RoleExpiry
  def role_ended(socket) do
    %{form: form, current_user: actor, current_org: org} = socket.assigns

    case KilnCMSWeb.RoleExpiry.reread(fn ->
           CMS.get_form(form.id, actor: actor, tenant: org)
         end) do
      {:ok, _form} -> {:ok, assign(socket, :actor, actor)}
      :undecided -> :undecided
      {:error, _refused} -> {:leave, :admin}
    end
  end

  # The palette: every field type with a friendly label + icon. A function
  # (not an attribute) so gettext resolves per-request locale.
  defp palette do
    [
      %{type: :string, label: gettext("Single line text"), icon: "hero-pencil"},
      %{type: :text, label: gettext("Paragraph text"), icon: "hero-bars-3-bottom-left"},
      %{type: :email, label: gettext("Email"), icon: "hero-at-symbol"},
      %{type: :integer, label: gettext("Number"), icon: "hero-hashtag"},
      %{type: :boolean, label: gettext("Checkbox"), icon: "hero-check-circle"},
      %{type: :date, label: gettext("Date"), icon: "hero-calendar"},
      %{type: :time, label: gettext("Time"), icon: "hero-clock"},
      %{type: :datetime, label: gettext("Date and time"), icon: "hero-calendar-days"},
      %{type: :select, label: gettext("Dropdown"), icon: "hero-chevron-up-down"},
      %{type: :radio, label: gettext("Radio buttons"), icon: "hero-stop-circle"},
      %{type: :checkboxes, label: gettext("Checkbox group"), icon: "hero-list-bullet"},
      %{type: :phone, label: gettext("Phone"), icon: "hero-phone"},
      %{type: :url, label: gettext("Web address"), icon: "hero-link"},
      %{type: :number, label: gettext("Number (range)"), icon: "hero-calculator"},
      %{type: :rating, label: gettext("Rating"), icon: "hero-star"},
      %{type: :hidden, label: gettext("Hidden field"), icon: "hero-eye-slash"},
      %{type: :file, label: gettext("File upload"), icon: "hero-paper-clip"}
    ]
  end

  # The types the settings panel offers for a field of `type`. A file upload
  # (#2263) and any other kind are never changed into each other (the
  # resource refuses it): what is stored for one means nothing to the other.
  defp type_choices(:file), do: Enum.filter(palette(), &(&1.type == :file))
  defp type_choices(_type), do: Enum.reject(palette(), &(&1.type == :file))

  # Types whose value is picked from `options`.
  @choice_types [:select, :radio, :checkboxes]

  # Types with no free-text input to put a placeholder in. A browser's time
  # and date-and-time pickers never show one.
  defp no_placeholder?(type),
    do:
      type in [:boolean, :select, :radio, :checkboxes, :rating, :hidden, :time, :datetime, :file]

  defp starter_options, do: [gettext("Option 1"), gettext("Option 2")]

  # What a new field of `type` starts with beyond its name and label. A file
  # upload (#2263) carries no options, placeholder, default or range at all.
  defp starter_attrs(:file), do: %{}
  defp starter_attrs(type) when type in @choice_types, do: %{options: starter_options()}
  defp starter_attrs(_type), do: %{options: []}

  # --- tabs --------------------------------------------------------------------

  @impl true
  def handle_event("set_tab", %{"tab" => tab}, socket) when is_binary(tab) do
    tab = Map.get(@tabs, tab, :fields)
    socket = assign(socket, :tab, tab)
    socket = if tab == :entries, do: reload_submissions(socket), else: socket
    {:noreply, socket}
  end

  # --- fields ------------------------------------------------------------------

  def handle_event("add_field", %{"type" => type}, socket) when is_binary(type) do
    fields = socket.assigns.all_fields
    entry = Enum.find(palette(), &(Atom.to_string(&1.type) == type))

    if entry do
      attrs =
        Map.merge(
          %{
            form_id: socket.assigns.form.id,
            name: KilnCMS.Forms.unique_field_name(Atom.to_string(entry.type), fields),
            label: entry.label,
            field_type: entry.type,
            position: next_position(fields)
          },
          starter_attrs(entry.type)
        )

      case CMS.create_form_field(attrs, actor_opts(socket)) do
        {:ok, field} ->
          {:noreply, socket |> reload_fields() |> select_field(field.id)}

        {:error, error} ->
          {:noreply, put_flash(socket, :error, field_error_message(error))}
      end
    else
      {:noreply, socket}
    end
  end

  # A page break (#2266): not a palette type, since it asks nothing. Named
  # `step_N`, N counting the breaks already there. Its title carries no
  # number, which a reorder would make wrong: the public progress line
  # numbers the steps.
  def handle_event("add_page_break", _params, socket) do
    fields = socket.assigns.all_fields
    count = Enum.count(fields, &Logic.page_break?/1)

    attrs = %{
      form_id: socket.assigns.form.id,
      name: page_break_name(count + 1, fields),
      label: gettext("New step"),
      field_type: :page_break,
      position: next_position(fields)
    }

    case CMS.create_form_field(attrs, actor_opts(socket)) do
      {:ok, field} ->
        {:noreply, socket |> reload_fields() |> select_field(field.id)}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, field_error_message(error))}
    end
  end

  def handle_event("select_field", %{"id" => id}, socket) when is_binary(id) do
    if Enum.any?(socket.assigns.fields, &(&1.id == id)) do
      {:noreply, select_field(socket, id)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("deselect_field", _params, socket) do
    {:noreply, select_field(socket, nil)}
  end

  # Both the panel's `phx-change` and its `phx-submit` (the Save button, or
  # Enter in any of its inputs) land here. A change event names the one input
  # that changed in `_target` and saves only that; a submit carries no target
  # and saves the whole panel.
  def handle_event("update_field", %{"field" => %{"id" => id} = params} = event, socket)
      when is_binary(id) do
    case Enum.find(socket.assigns.fields, &(&1.id == id)) do
      nil -> {:noreply, socket}
      field -> {:noreply, save_field(socket, field, edited_params(params, event["_target"]))}
    end
  end

  # --- conditional logic (#2262) -------------------------------------------------

  # Each edit saves at once, like the panel's other inputs, as the acting
  # admin: `FormField` writes are admin-only, so the policy decides.
  def handle_event("add_condition", %{"id" => id}, socket) when is_binary(id) do
    with_condition_field(socket, id, fn state, targets ->
      FormConditionsBuilder.add(state, targets)
    end)
  end

  def handle_event("update_condition", %{"field_id" => id} = params, socket) when is_binary(id) do
    with_condition_field(socket, id, fn state, targets ->
      FormConditionsBuilder.apply_params(state, params["condition"], targets)
    end)
  end

  def handle_event("remove_condition_row", %{"id" => id, "index" => index}, socket)
      when is_binary(id) and is_binary(index) do
    case Integer.parse(index) do
      {index, ""} ->
        with_condition_field(socket, id, fn state, _targets ->
          FormConditionsBuilder.remove(state, index)
        end)

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("clear_condition", %{"id" => id}, socket) when is_binary(id) do
    with_condition_field(socket, id, fn _state, _targets -> FormConditionsBuilder.new(nil) end)
  end

  def handle_event("duplicate_field", %{"id" => id}, socket) when is_binary(id) do
    fields = socket.assigns.fields

    case Enum.find(fields, &(&1.id == id)) do
      nil -> {:noreply, socket}
      # A page break is added, not copied: its name and title count steps.
      %{field_type: :page_break} -> {:noreply, socket}
      field -> copy_field(socket, field, fields, socket.assigns.all_fields)
    end
  end

  def handle_event("delete_field", %{"id" => id}, socket) when is_binary(id) do
    with %FormField{} = field <- Enum.find(socket.assigns.fields, &(&1.id == id)),
         # A refusal (the autoresponder still names the field, #2343) must
         # say why the field is still there.
         {:error, error} <- CMS.destroy_form_field(field, actor_opts(socket)) do
      {:noreply, put_flash(socket, :error, field_error_message(error))}
    else
      _deleted_or_unknown ->
        socket = reload_fields(socket)

        if socket.assigns.selected_id == id,
          do: {:noreply, select_field(socket, nil)},
          else: {:noreply, socket}
    end
  end

  # Pushed by the Sortable hook with the canvas' new data-sort-id order.
  def handle_event("reorder", %{"order" => order}, socket) when is_list(order) do
    {:noreply, socket |> apply_order(order) |> reload_fields()}
  end

  # --- form settings -----------------------------------------------------------

  # Each settings tab's `phx-change` (#3552). It saves nothing and checks
  # nothing: it only records the one input that changed, so an input the admin
  # hasn't touched keeps rendering what is stored. The save re-checks
  # authorization, as before.
  def handle_event("draft_form", %{"_target" => ["form", key], "form" => params}, socket)
      when is_binary(key) and is_map(params) do
    case params do
      %{^key => value} when is_binary(value) ->
        {:noreply, put_drafts(socket, %{key => value})}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("draft_form", _params, socket), do: {:noreply, socket}

  def handle_event("save_form", %{"form" => params}, socket) when is_map(params) do
    opts = actor_opts(socket)
    # The operator may have configured (or removed) a provider since this page
    # mounted (#2503): the toggle renders from what is true now.
    socket = assign_challenge(socket)

    with {:ok, attrs} <- form_params(params, socket.assigns.form),
         {:ok, fresh} <- CMS.get_form(socket.assigns.form.id, opts),
         :ok <- check_unchanged(socket, fresh, params),
         {:ok, form} <- CMS.update_form(fresh, attrs, opts) do
      {:noreply,
       socket
       |> assign(:form, form)
       |> assign_uploads_off()
       |> drop_saved_draft(params)
       |> assign_embed_policy(form)
       |> assign_redirect_status(form)
       |> assign(:page_title, form.name)
       |> put_flash(:info, saved_message(fresh, form))}
    else
      {:error, {:changed, fresh, keys}} ->
        {:noreply, refuse_changed(socket, fresh, params, keys)}

      {:error, message} when is_binary(message) ->
        {:noreply, socket |> keep_draft(params) |> put_flash(:error, message)}

      {:error, error} ->
        redirect_error = FormRedirectMessages.redirect_error(error)

        {:noreply,
         socket
         |> keep_draft(params)
         |> note_redirect_error(params, redirect_error)
         |> put_flash(
           :error,
           redirect_error ||
             ash_error_message(error,
               forbidden: gettext("You don't have permission to change this form."),
               labels: setting_labels()
             )
         )}
    end
  end

  # The Entries tab's offer once a form is full (#3843): a full form keeps
  # showing its fields until a submission is refused, so stop it here.
  def handle_event("deactivate_full_form", _params, socket) do
    opts = actor_opts(socket)

    with {:ok, fresh} <- CMS.get_form(socket.assigns.form.id, opts),
         {:ok, form} <- CMS.update_form(fresh, %{active: false}, opts) do
      {:noreply,
       socket
       |> assign(:form, form)
       |> drop_saved_draft(%{"active" => "false"})
       |> put_flash(
         :info,
         gettext(
           "Form deactivated. It no longer shows its fields or takes entries. To say why, add a closed message on the General tab."
         )
       )}
    else
      {:error, error} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ash_error_message(error,
             forbidden: gettext("You don't have permission to change this form."),
             labels: setting_labels()
           )
         )}
    end
  end

  # The opt-in rewrite of a rename's entries (#2344). Acts on the rename the
  # panel last reported (`@pending_key_rename`), never on names from the
  # client; `CMS.rename_form_submission_key/4` re-checks it against the
  # form's fields as they are now, and is admin-only.
  def handle_event("rename_entry_keys", _params, socket) do
    case socket.assigns[:pending_key_rename] do
      %{field_id: field_id, from: from, to: to} when field_id == socket.assigns.selected_id ->
        {:noreply, rename_entry_keys(socket, field_id, from, to)}

      _none ->
        {:noreply, socket}
    end
  end

  # --- submissions (moderation, #477) ------------------------------------------

  def handle_event("delete_submission", %{"id" => id}, socket) when is_binary(id) do
    opts = actor_opts(socket)

    with {:ok, submission} <- CMS.get_form_submission(id, opts) do
      CMS.destroy_form_submission(submission, opts)
    end

    # A row deleted by its own trash icon (not bulk-delete, which doesn't
    # exist yet) can be one a checkbox had selected — drop it so the "N
    # selected" bar doesn't count a row that's gone, and a later bulk action
    # doesn't silently no-op trying to find it.
    selected = MapSet.delete(socket.assigns.selected_submissions, id)

    {:noreply, socket |> assign(:selected_submissions, selected) |> reload_submissions()}
  end

  def handle_event("filter_status", %{"status" => status}, socket) when is_binary(status) do
    {:noreply,
     socket
     |> assign(:status_filter, parse_status(status))
     |> assign(:selected_submissions, MapSet.new())
     |> reload_submissions()}
  end

  def handle_event("toggle_select", %{"id" => id}, socket) when is_binary(id) do
    selected = socket.assigns.selected_submissions

    updated =
      if MapSet.member?(selected, id),
        do: MapSet.delete(selected, id),
        else: MapSet.put(selected, id)

    {:noreply, assign(socket, :selected_submissions, updated)}
  end

  def handle_event("select_all_visible", _params, socket) do
    ids = for s <- socket.assigns.submissions, markable?(s), into: MapSet.new(), do: s.id
    {:noreply, assign(socket, :selected_submissions, ids)}
  end

  def handle_event("clear_selection", _params, socket),
    do: {:noreply, assign(socket, :selected_submissions, MapSet.new())}

  def handle_event("mark_submission_spam", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, mark(socket, [id], :mark_form_submission_spam)}

  def handle_event("mark_submission_reviewed", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, mark(socket, [id], :mark_form_submission_reviewed)}

  def handle_event("bulk_mark_spam", _params, socket),
    do:
      {:noreply,
       mark(
         socket,
         MapSet.to_list(socket.assigns.selected_submissions),
         :mark_form_submission_spam
       )}

  def handle_event("bulk_mark_reviewed", _params, socket) do
    {:noreply,
     mark(
       socket,
       MapSet.to_list(socket.assigns.selected_submissions),
       :mark_form_submission_reviewed
     )}
  end

  # --- embed -------------------------------------------------------------------

  def handle_event("copied", _params, socket),
    do: {:noreply, put_flash(socket, :info, gettext("Embed code copied to clipboard."))}

  defp rename_entry_keys(socket, field_id, from, to) do
    opts = Keyword.put(actor_opts(socket), :context, socket.assigns[:security_context] || %{})

    case CMS.rename_form_submission_key(socket.assigns.form.id, field_id, from, to, opts) do
      {:ok, %{renamed: renamed, skipped: skipped}} ->
        notices =
          Enum.reject(
            [
              renamed > 0 &&
                ngettext(
                  "Renamed the key “%{old}” to “%{new}” in %{count} entry.",
                  "Renamed the key “%{old}” to “%{new}” in %{count} entries.",
                  renamed,
                  old: from,
                  new: to
                ),
              skipped > 0 &&
                ngettext(
                  "%{count} entry already had a value under “%{new}” and keeps “%{old}”.",
                  "%{count} entries already had a value under “%{new}” and keep “%{old}”.",
                  skipped,
                  old: from,
                  new: to
                )
            ],
            &(&1 in [nil, false])
          )

        socket
        |> assign(:field_notices, notices)
        |> assign(:pending_key_rename, nil)
        |> reload_submissions()

      {:error, %Ash.Error.Forbidden{}} ->
        put_flash(socket, :error, gettext("You don't have permission to change these entries."))

      {:error, %Ash.Error.Invalid{} = error} ->
        if stale_rename?(error) do
          socket
          |> assign(:pending_key_rename, nil)
          |> put_flash(
            :error,
            gettext(
              "The entries were not changed: the field's machine name has changed again since. Rename it once more to see what is left under the old key."
            )
          )
        else
          entries_not_changed(socket)
        end

      {:error, _failed} ->
        entries_not_changed(socket)
    end
  end

  # The rename no longer stands: `RenameKey` refused it on `from` or `to`.
  defp stale_rename?(%Ash.Error.Invalid{errors: errors}) do
    Enum.any?(errors, fn
      %Ash.Error.Changes.InvalidArgument{field: field} -> field in [:from, :to]
      _other -> false
    end)
  end

  defp entries_not_changed(socket),
    do:
      put_flash(socket, :error, gettext("The entries could not be changed. Nothing was written."))

  # A slug change moves a form's public page, its embed document and its API
  # path, and Kiln leaves no redirect behind (#2339): `CMS.Redirect` points at
  # content records, never at a form. So the save says which address stopped
  # answering, at the moment it happens. That goes by whether the form answered
  # before the save, which an inactive one with a closed message did (#3894);
  # any other inactive form had no public address to break. The new address is
  # named only when it answers after the save.
  defp saved_message(%{slug: old} = before, %{slug: new} = form) when old != new do
    cond do
      not Availability.answers_publicly?(before) ->
        gettext("Saved.")

      Availability.answers_publicly?(form) ->
        gettext(
          "Saved. The form's address is now /forms/%{new}. Links and embed code that use /forms/%{old} no longer work: Kiln does not redirect them.",
          new: new,
          old: old
        )

      true ->
        gettext(
          "Saved. Links and embed code that use /forms/%{old} no longer work: Kiln does not redirect them.",
          old: old
        )
    end
  end

  defp saved_message(_before, _after), do: gettext("Saved.")

  # The form's public page (#2138), on the org's own host like the snippet.
  defp public_url(form, org), do: KilnCMSWeb.Tenant.base_url(org) <> "/forms/" <> form.slug

  # Whether a form on this site can ask for human verification (#2249), whose
  # settings decide that (#2505), and whether its provider makes visitors
  # interact (#2508), read from the configuration in effect now.
  defp assign_challenge(socket) do
    {status, config} = SiteSettings.resolve(socket.assigns.current_org.id)

    socket
    |> assign(:challenge_status, status)
    |> assign(:challenge_broken, status == :held or secret_unreadable?(status, config))
    |> assign(:challenge_available, KilnCMS.Challenge.forms_available?(config))
    |> assign(:challenge_interactive, interactive?(config))
  end

  # The site's own secret no longer decrypts, so everything its forms are sent
  # is held while the page still looks fine.
  defp secret_unreadable?(:site, config),
    do: SiteSettings.secret(config) == {:error, :unreadable}

  defp secret_unreadable?(_status, _config), do: false

  defp challenge_unavailable_text(:none),
    do:
      gettext(
        "No human-verification provider is set up. A site admin can add this site's own keys, or the operator can set one up for every site."
      )

  defp challenge_unavailable_text(:site_off),
    do: gettext("Human verification is turned off for every form on this site.")

  defp challenge_unavailable_text(:held),
    do: gettext("This site's human-verification settings can't be used right now.")

  defp challenge_unavailable_text(_not_allowed),
    do:
      gettext(
        "Human verification isn't available on this deployment. Ask the operator to configure it."
      )

  defp interactive?(%{descriptor: %{interactive: interactive}}), do: interactive == true
  defp interactive?(_config), do: false

  # A console "Learn more" link to a section of a guide: `docs/forms.md`
  # (#3813) unless `doc` names another (#2503).
  attr :id, :string, required: true
  attr :section, :string, required: true
  attr :doc, :string, default: "forms.md"

  defp learn_more(assigns) do
    ~H"""
    <a
      id={@id}
      href={docs_url(@doc <> "#" <> @section)}
      target="_blank"
      rel="noopener"
      class="link inline-flex items-center gap-1 font-medium text-primary-ink"
    >
      {gettext("Learn more")}
      <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
      <span class="sr-only">{gettext("(opens in a new tab)")}</span>
    </a>
    """
  end

  # The one-line snippet an embedder pastes on their site (see `/embed.js`) —
  # on the org's own host (#557); shared with the forms list.
  defp embed_snippet(slug, org), do: KilnCMSWeb.Embed.form_snippet(slug, org)

  # Since #562 the shipped default is same-origin only, so a copied snippet on a
  # third-party page renders blank until an origin is allowed. Say so here —
  # otherwise the only signal is a console CSP violation on someone else's site.
  #
  # One value, not a boolean and a label: it is the policy that will actually be
  # served for *this* form (#648), and `nil` is how "nobody but this site" is
  # spelled. Computed once when `:form` is assigned rather than per render,
  # since building it scans the allowlist.
  #
  # `EmbedPolicy.effective/1` first, so a form with no list of its own shows
  # its org's configured default here too (#1131) — otherwise this panel would
  # tell an admin their form is closed while the served response is actually
  # governed by an org-wide allowlist nobody here can see.
  defp assign_embed_policy(socket, form) do
    label = form |> EmbedPolicy.effective() |> KilnCMSWeb.Embed.allowed_origins_label()
    assign(socket, :embed_origins_label, label)
  end

  # The Embed tab edits `embed_origins` as one line of origins, with a radio for
  # which of its three states is meant — `nil` (inherit the deployment's
  # `EMBED_ORIGINS`) and `[]` (same-origin only, whatever the deployment allows)
  # render identically as an empty box, so the box alone cannot say which was
  # intended. Classified by `KilnCMSWeb.Embed`, the one place that reads the
  # attribute's shape, rather than by a fourth copy of the tri-state here.
  defp embed_mode(form) do
    case KilnCMSWeb.Embed.own_origins(form) do
      :deployment -> "inherit"
      [] -> "closed"
      _list -> "list"
    end
  end

  defp embed_origins_value(%{embed_origins: origins}) when is_list(origins),
    do: Enum.join(origins, ", ")

  defp embed_origins_value(_form), do: ""

  # A refused save keeps everything the tab submitted, as typed, so the admin
  # fixes the value the error names instead of retyping the rest. The Embed
  # tab's origins are a whole list in one box (#648); the Confirmations tab
  # keeps all of its fields (#2264).
  defp keep_draft(socket, params) do
    put_drafts(socket, Map.filter(params, fn {_key, value} -> is_binary(value) end))
  end

  # Typed values join the draft. A key new to it remembers the stored value it
  # was typed over (`:draft_base`); one already drafted keeps its first base,
  # so typing twice is still checked against what the admin started from.
  defp put_drafts(socket, typed) do
    form = socket.assigns.form

    base =
      Enum.reduce(typed, socket.assigns.draft_base, fn {key, _value}, base ->
        Map.put_new_lazy(base, key, fn -> stored_value(form, key) end)
      end)

    socket
    |> assign(:form_draft, Map.merge(socket.assigns.form_draft, typed))
    |> assign(:draft_base, base)
  end

  # What an input on a settings tab shows for `key` when nothing is drafted:
  # the same value its `shown/3` falls back to in the template.
  defp stored_value(form, "active"), do: to_string(form.active)
  defp stored_value(form, "challenge"), do: to_string(form.challenge)
  defp stored_value(form, "autoresponder_enabled"), do: to_string(form.autoresponder_enabled)

  # A choice a later release stored shows as "omit", which is how this release
  # treats it, so saving the tab stores `:omit` in its place: the answers stay
  # out of the mail either way.
  defp stored_value(form, "notify_contents"),
    do: form |> NotificationContents.choice() |> to_string()

  defp stored_value(form, "embed_mode"), do: embed_mode(form)
  defp stored_value(form, "embed_origins"), do: embed_origins_value(form)
  defp stored_value(form, "opens_at"), do: local_input(form.opens_at, DateLimits.time_zone(form))

  defp stored_value(form, "closes_at"),
    do: local_input(form.closes_at, DateLimits.time_zone(form))

  defp stored_value(form, key) when is_map_key(@draft_tabs, key),
    do: Map.get(form, String.to_existing_atom(key))

  defp stored_value(_form, _key), do: nil

  # The keys a tab would save that someone else has changed since this page
  # read them (#3590): against the stored value a draft was typed over, or,
  # for an input not typed in, the value this page shows. Nothing on this page
  # pushes another admin's saves, so this is checked at the save, against a
  # fresh read.
  defp check_unchanged(socket, fresh, params) do
    %{form: form, draft_base: base} = socket.assigns

    changed =
      for key <- Map.keys(params),
          is_map_key(@draft_tabs, key),
          Map.get_lazy(base, key, fn -> stored_value(form, key) end) != stored_value(fresh, key),
          do: key

    if changed == [], do: :ok, else: {:error, {:changed, fresh, changed}}
  end

  # A save refused by `check_unchanged/3`: the page takes the fresh form, what
  # the admin typed stays on screen, and those keys are checked against the
  # fresh values from now on, so a second Save writes. A changed input the
  # admin never typed in shows the other admin's value instead.
  defp refuse_changed(socket, fresh, params, keys) do
    untouched = Enum.reject(keys, &is_map_key(socket.assigns.form_draft, &1))
    socket = keep_draft(socket, params)

    rebased =
      socket.assigns.draft_base
      |> Map.merge(Map.new(keys, &{&1, stored_value(fresh, &1)}))
      |> Map.drop(untouched)

    tab = Map.fetch!(@draft_tabs, hd(keys))

    message =
      gettext(
        "Another admin changed %{fields} after you started editing. Check your changes and save again.",
        fields: keys |> Enum.sort() |> Enum.map(&draft_label/1) |> quoted_list()
      )

    socket
    |> assign(:form_draft, Map.drop(socket.assigns.form_draft, untouched))
    |> assign(:draft_base, rebased)
    |> assign(:draft_conflicts, Map.put(socket.assigns.draft_conflicts, tab, message))
    |> assign(:form, fresh)
    |> assign_uploads_off()
    |> assign_embed_policy(fresh)
    |> assign_redirect_status(fresh)
    |> assign(:page_title, fresh.name)
  end

  # A settings input's name, as its label says it.
  # Each setting's label, by attribute, for a refused save's flash (#3859).
  @doc false
  # Public for the Forms page, which creates and duplicates forms (#3865).
  @spec setting_labels() :: %{atom() => String.t()}
  def setting_labels,
    do:
      Map.new(@draft_tabs, fn {key, _tab} -> {String.to_existing_atom(key), draft_label(key)} end)

  defp draft_label("name"), do: gettext("Name")
  defp draft_label("slug"), do: gettext("Slug")
  defp draft_label("description"), do: gettext("Description")
  defp draft_label("submit_label"), do: gettext("Submit button label")
  defp draft_label("active"), do: gettext("Active")
  defp draft_label("time_zone"), do: gettext("Time zone")
  defp draft_label("challenge"), do: gettext("Human verification")
  defp draft_label("opens_at"), do: gettext("Opens")
  defp draft_label("closes_at"), do: gettext("Closes")
  defp draft_label("max_entries"), do: gettext("Maximum entries")
  defp draft_label("max_entries_per_email"), do: gettext("Maximum entries per email address")
  defp draft_label("closed_message"), do: gettext("Message while closed")
  defp draft_label("retention_days"), do: gettext("Keep entries")
  defp draft_label("notify_email"), do: gettext("Notify email")
  defp draft_label("notify_contents"), do: gettext("What the email contains")
  defp draft_label("success_message"), do: gettext("Success message")
  defp draft_label("redirect_url"), do: gettext("Redirect after submission (optional)")
  defp draft_label("autoresponder_enabled"), do: gettext("Email the submitter a confirmation")
  defp draft_label("autoresponder_subject"), do: gettext("Subject")
  defp draft_label("autoresponder_body"), do: gettext("Body")
  defp draft_label("embed_mode"), do: gettext("Who may embed this form")
  defp draft_label("embed_origins"), do: gettext("Sites allowed to embed this form")

  # The keys on a tab whose draft differs from what is stored: typing a value
  # back to the stored one is not an unsaved change.
  defp unsaved_keys(draft, form) do
    for {key, value} <- draft, value != to_string(stored_value(form, key)), do: key
  end

  defp unsaved_tab?(draft, form, tab),
    do: Enum.any?(unsaved_keys(draft, form), &(Map.get(@draft_tabs, &1) == tab))

  # Only the Confirmations tab submits `redirect_url`.
  defp note_redirect_error(socket, %{"redirect_url" => _typed}, redirect_error),
    do: assign(socket, :redirect_error, redirect_error)

  defp note_redirect_error(socket, _params, _redirect_error), do: socket

  # A save drops exactly the keys it submitted. Another tab's save says nothing
  # about what is still unsaved in that tab.
  defp drop_saved_draft(socket, params) do
    keys = Map.keys(params)
    tabs = keys |> Enum.map(&Map.get(@draft_tabs, &1)) |> Enum.reject(&is_nil/1)

    socket =
      socket
      |> assign(:form_draft, Map.drop(socket.assigns.form_draft, keys))
      |> assign(:draft_base, Map.drop(socket.assigns.draft_base, keys))
      |> assign(:draft_conflicts, Map.drop(socket.assigns.draft_conflicts, tabs))

    if is_map_key(params, "redirect_url"),
      do: assign(socket, :redirect_error, nil),
      else: socket
  end

  # The draft keys whose text can hold `[field:…]` tokens: the two settings
  # `RewriteAutoresponderTokens` rewrites when a field is renamed. A rename
  # rewrites them the same way (#3590), so the admin's unsaved text stays and
  # the next save writes no token for a field that no longer exists. No other
  # setting holds tokens.
  @token_draft_keys ~w(autoresponder_subject autoresponder_body)

  # `before` and `form` are the form as read before and after the rename. The
  # rename's own rewrite of the stored template is not another admin's change,
  # so a drafted key whose base was the template before it moves its base
  # along; one whose base was already stale keeps it, and the save still says so.
  # Returns the socket and whether any draft was rewritten.
  defp rename_token_drafts(socket, before, form, old_name, new_name) do
    %{form_draft: draft, draft_base: base} = socket.assigns

    rewritten =
      %{
        autoresponder_subject: draft["autoresponder_subject"],
        autoresponder_body: draft["autoresponder_body"]
      }
      |> Autoresponder.rename_field_tokens(%{old_name => new_name})
      |> Map.new(fn {attribute, value} -> {Atom.to_string(attribute), value} end)

    rebased =
      for key <- @token_draft_keys,
          is_map_key(draft, key),
          Map.get(base, key) == stored_value(before, key),
          into: base,
          do: {key, stored_value(form, key)}

    socket =
      socket
      |> assign(:form_draft, Map.merge(draft, rewritten))
      |> assign(:draft_base, rebased)

    {socket, rewritten != %{}}
  end

  defp redirect_described_by(nil), do: "cf-redirect-help"
  defp redirect_described_by(_error), do: "cf-redirect-help cf-redirect-error"

  # Reads the site's list, so it's done when a form is loaded or saved and not
  # on every render.
  defp assign_redirect_status(socket, form),
    do: assign(socket, :redirect_status, Redirect.stored_status(form, socket.assigns.current_org))

  # Only the Embed tab submits `embed_mode`, and only then is `embed_origins`
  # translated — every other tab posts its own subset and must leave the framing
  # policy exactly as it found it, so the key is dropped rather than trusted.
  #
  # Returns `{:ok, params}` or `{:error, message}`: the radio and the box can
  # contradict each other, and every way of resolving that silently gets the
  # admin's intent wrong. Typing a list under "use the deployment default" would
  # throw the list away; picking "only these sites" with an empty box would save
  # `[]`, which is *closed* — the opposite of the radio, and shown as the other
  # radio on the next render. Both are a refusal instead.
  defp form_params(params, form) do
    with {:ok, params} <- embed_params(params),
         {:ok, params} <- schedule_params(params, form) do
      {:ok, limit_params(params)}
    end
  end

  # The schedule (#2264) is typed as wall-clock time in the form's zone: the
  # zone this save sets, when the General tab sends one, else the stored one.
  # Stored in UTC. A blank input clears its end of the window.
  defp schedule_params(params, form) do
    zone =
      case params do
        %{"time_zone" => zone} -> DateLimits.time_zone(%{time_zone: blank_to_nil(zone)})
        _other -> DateLimits.time_zone(form)
      end

    Enum.reduce_while(~w(opens_at closes_at), {:ok, params}, fn key, {:ok, acc} ->
      case Map.fetch(acc, key) do
        :error -> {:cont, {:ok, acc}}
        {:ok, typed} -> put_schedule_utc(acc, key, typed, zone)
      end
    end)
  end

  defp put_schedule_utc(params, key, typed, zone) do
    case utc_from_local(typed, zone) do
      {:ok, value} -> {:cont, {:ok, Map.put(params, key, value)}}
      :error -> {:halt, {:error, schedule_error(key)}}
    end
  end

  # The zone a drafted Time zone would read Opens and Closes in (#3843), when
  # it differs from the stored one and there is a schedule to move; nil
  # otherwise. The inputs keep the clock times they show, so saving moves the
  # moments the form opens and closes. A zone still being typed (one this
  # server doesn't know) says nothing: the save would refuse it.
  defp schedule_zone_change(draft, form) do
    with %{"time_zone" => typed} <- draft,
         typed = blank_to_nil(typed),
         true <- is_nil(typed) or KilnCMS.Events.known_time_zone?(typed),
         zone = DateLimits.time_zone(%{time_zone: typed}),
         true <- zone != DateLimits.time_zone(form),
         true <- Enum.any?(~w(opens_at closes_at), &scheduled?(draft, form, &1)) do
      zone
    else
      _no_change -> nil
    end
  end

  defp scheduled?(draft, form, key),
    do: blank_to_nil(shown(draft, key, stored_value(form, key))) != nil

  defp schedule_error("opens_at"),
    do: gettext("Enter the opening time as a date and a time, like 2026-12-01 09:00.")

  defp schedule_error("closes_at"),
    do: gettext("Enter the closing time as a date and a time, like 2026-12-01 17:00.")

  # Blank limits clear them, rather than reaching the integer cast as "".
  defp limit_params(params) do
    Enum.reduce(~w(max_entries max_entries_per_email closed_message retention_days), params, fn
      key, acc ->
        case acc do
          %{^key => typed} -> Map.put(acc, key, blank_to_nil(typed))
          _absent -> acc
        end
    end)
  end

  defp blank_to_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_to_nil(value), do: value

  # A `datetime-local` value (`2026-12-01T09:00`, seconds optional) in `zone`
  # as UTC.
  # A wall-clock time that a clock change skips is moved past the gap; one it
  # repeats is the first of the two.
  defp utc_from_local(typed, zone) do
    with value when is_binary(value) <- blank_to_nil(typed),
         {:ok, naive} <- parse_local(String.trim(value)) do
      case DateTime.from_naive(naive, zone) do
        {:ok, local} -> {:ok, DateTime.shift_zone!(local, "Etc/UTC")}
        {:ambiguous, first, _second} -> {:ok, DateTime.shift_zone!(first, "Etc/UTC")}
        {:gap, _before, just_after} -> {:ok, DateTime.shift_zone!(just_after, "Etc/UTC")}
        {:error, _reason} -> :error
      end
    else
      nil -> {:ok, nil}
      _invalid -> :error
    end
  end

  defp parse_local(<<_date::binary-size(10), "T", _hm::binary-size(5)>> = value),
    do: NaiveDateTime.from_iso8601(value <> ":00")

  defp parse_local(value), do: NaiveDateTime.from_iso8601(value)

  # A stored UTC time as a `datetime-local` value in `zone`, to the minute.
  defp local_input(nil, _zone), do: nil

  defp local_input(%DateTime{} = utc, zone) do
    local =
      case DateTime.shift_zone(utc, zone) do
        {:ok, local} -> local
        {:error, _reason} -> utc
      end

    local |> DateTime.to_naive() |> NaiveDateTime.to_iso8601() |> binary_part(0, 16)
  end

  defp embed_params(%{"embed_mode" => mode} = params) do
    origins = KilnCMS.Config.OriginList.parse_list(params["embed_origins"])

    case {mode, origins} do
      {"inherit", []} ->
        {:ok, params |> Map.delete("embed_mode") |> Map.put("embed_origins", nil)}

      {"closed", []} ->
        {:ok, params |> Map.delete("embed_mode") |> Map.put("embed_origins", [])}

      {"list", [_ | _]} ->
        {:ok, params |> Map.delete("embed_mode") |> Map.put("embed_origins", origins)}

      {"list", []} ->
        {:error, gettext("Add at least one site to embed on, or choose “This site only”.")}

      {mode, [_ | _]} when mode in ["inherit", "closed"] ->
        {:error,
         gettext("Choose “Only these sites” to use the list you typed, or clear the box.")}

      _unknown_mode ->
        {:error, gettext("Something went wrong.")}
    end
  end

  defp embed_params(params), do: {:ok, Map.delete(params, "embed_origins")}

  # --- submissions: moderation helpers (#477) -----------------------------------

  defp mark(socket, ids, action) do
    opts = actor_opts(socket)

    # Entries a full form refused to take out of spam (#3813).
    refused =
      Enum.count(ids, fn id ->
        with {:ok, submission} <- CMS.get_form_submission(id, opts),
             {:error, error} <- apply(CMS, action, [submission, %{}, opts]) do
          entry_limit?(error)
        else
          _marked_or_gone -> false
        end
      end)

    socket
    |> assign(:selected_submissions, MapSet.new())
    |> reload_submissions()
    |> refused_flash(refused)
  end

  defp entry_limit?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%FormEntryLimit{}, &1))

  defp entry_limit?(_error), do: false

  defp refused_flash(socket, 0), do: socket

  defp refused_flash(socket, refused) do
    put_flash(
      socket,
      :error,
      ngettext(
        "This form already holds its maximum number of entries, so %{count} entry stays in spam. Delete entries or raise Maximum entries to make room.",
        "This form already holds its maximum number of entries, so %{count} entries stay in spam. Delete entries or raise Maximum entries to make room.",
        refused
      )
    )
  end

  defp parse_status("all"), do: nil

  defp parse_status(status) when status in ~w(new reviewed spam),
    do: String.to_existing_atom(status)

  defp parse_status(_status), do: nil

  # A function (not an attribute) so gettext resolves per-request locale,
  # same reasoning as `palette/0`.
  defp status_filters do
    [
      {"all", gettext("All")},
      {"new", gettext("New")},
      {"reviewed", gettext("Reviewed")},
      {"spam", gettext("Spam")}
    ]
  end

  defp export_query(nil), do: []
  defp export_query(status), do: [status: status]

  # Same `bg-<tone>/15 text-<tone>-ink` convention as
  # `content_editor_live.ex`'s `state_badge_class/1` — the hand-authored kit
  # has no `.badge-*` classes, so a DaisyUI-named one here would render with
  # no styling at all.
  defp status_badge_class(:new), do: "bg-info/15 text-info-ink"
  defp status_badge_class(:reviewed), do: "bg-success/15 text-success-ink"
  defp status_badge_class(:spam), do: "bg-error/15 text-error-ink"
  # A status a newer release wrote (#3508), labelled by its stored text.
  defp status_badge_class(_unknown), do: "bg-base-content/10 text-base-content/70"

  # The General tab's availability badge (#2264), by the schedule and the
  # `active` flag; whether the form is full shows on the Entries tab.
  defp availability_badge_class(:open), do: "bg-success/15 text-success-ink"
  defp availability_badge_class({:closed, _reason}), do: "bg-base-200 text-base-content/80"

  defp availability_label(:open), do: gettext("Open now")
  defp availability_label({:closed, :inactive}), do: gettext("Inactive")
  defp availability_label({:closed, :not_open_yet}), do: gettext("Not open yet")
  defp availability_label({:closed, :ended}), do: gettext("Closed")

  defp status_label(:new), do: gettext("New")
  defp status_label(:reviewed), do: gettext("Reviewed")
  defp status_label(:spam), do: gettext("Spam")
  defp status_label(unknown), do: to_string(unknown)

  # An entry in a status only a newer release knows is not re-marked here
  # (#3508); `FormSubmission`'s two re-marks refuse it as well.
  defp markable?(%{status: status}), do: status in [:new, :reviewed, :spam]

  # What human verification decided for a submission (#2249).
  defp challenge_label(:passed), do: gettext("Verified")

  defp challenge_label(held) when held in [:missing, :wrong_host, :unavailable],
    do: gettext("Held")

  # An outcome a newer release added (#3508) may be a pass: its stored text.
  defp challenge_label(unknown), do: to_string(unknown)

  defp challenge_title(:passed), do: gettext("Passed the human-verification check.")
  defp challenge_title(:missing), do: gettext("Held: sent without completing the check.")

  defp challenge_title(:wrong_host),
    do: gettext("Held: the check was completed on a hostname this form doesn't accept.")

  defp challenge_title(:unavailable),
    do: gettext("Held: the check couldn't be verified.")

  defp challenge_title(unknown), do: to_string(unknown)

  # Why a stored field's name is reserved, for its settings panel.
  defp reserved_name_note(name) do
    case KilnCMS.Forms.reserved_field_reason(name) do
      :honeypot ->
        gettext(
          "“%{name}” is reserved for spam protection: a visitor who fills this field has their submission discarded. Give it another machine name.",
          name: name
        )

      :locale ->
        gettext(
          "“%{name}” is reserved for the submission's language: a visitor's answer to this field is also recorded as the language the submission was sent in. Give it another machine name.",
          name: name
        )
    end
  end

  # --- data --------------------------------------------------------------------

  defp copy_field(socket, field, fields, all_fields) do
    attrs =
      field
      |> KilnCMS.Forms.copyable_field_attrs()
      |> Map.merge(%{
        form_id: field.form_id,
        name: KilnCMS.Forms.unique_field_name(field.name, all_fields),
        position: field.position
      })

    case CMS.create_form_field(attrs, actor_opts(socket)) do
      {:ok, copy} ->
        # Slot the copy right after its original, then renumber everything.
        # The copy goes in the list the reorder works from too: it was created
        # at its original's position, and a reorder skips ids it wasn't given,
        # so without it the copy would keep sharing that position.
        order = fields |> Enum.map(& &1.id) |> insert_after(field.id, copy.id)

        # The copy is its own, already-saved write: a refused reorder keeps
        # it (sharing its original's position) and says which field to fix.
        {:noreply,
         socket
         |> assign(:fields, fields ++ [copy])
         |> apply_order(order)
         |> reload_fields()
         |> select_field(copy.id)
         |> note_dropped_default(field)}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, field_error_message(error))}
    end
  end

  # A default an older release saved that the public form can't pre-select
  # (#2718) is left off the copy (`KilnCMS.Forms.copyable_field_attrs/1`),
  # whose create would refuse it; say so.
  defp note_dropped_default(socket, field) do
    if FormFieldConfig.default_value_matches?(field) do
      socket
    else
      put_flash(
        socket,
        :info,
        gettext(
          "The copy was made without the default value “%{value}”, which pre-selects nothing.",
          value: field.default_value
        )
      )
    end
  end

  # The selected field `id`, its condition state changed by `fun`, saved.
  defp with_condition_field(socket, id, fun) do
    case Enum.find(socket.assigns.fields, &(&1.id == id)) do
      %FormField{} = field when id == socket.assigns.selected_id ->
        targets = condition_targets(field, socket.assigns.fields)
        state = fun.(socket.assigns.condition_state, targets)
        {:noreply, save_condition(socket, field, state, targets)}

      _unknown_or_not_selected ->
        {:noreply, socket}
    end
  end

  defp save_condition(socket, field, state, targets) do
    case FormConditionsBuilder.condition_params(state, targets) do
      :keep -> assign(socket, :condition_state, state)
      condition -> persist_condition(socket, field, state, condition)
    end
  end

  defp persist_condition(socket, field, state, condition) do
    case CMS.update_form_field(field, %{condition: condition}, actor_opts(socket)) do
      {:ok, _updated} ->
        socket
        |> reload_fields()
        |> assign_condition(field.id)
        |> assign(:field_errors, Map.delete(socket.assigns.field_errors, "condition"))
        |> assign(:condition_status, gettext("Saved."))
        # A later change to the field: what an earlier rename meant is no
        # longer the news.
        |> assign(:field_notices, [])
        |> assign(:pending_key_rename, nil)

      {:error, error} ->
        {slotted, unslotted} = Map.split(input_errors(error), ["condition"])

        socket =
          socket
          |> assign(:condition_state, state)
          |> assign(:condition_status, nil)
          |> assign(:field_errors, Map.merge(socket.assigns.field_errors, slotted))

        if slotted == %{} or unslotted != %{},
          do: put_flash(socket, :error, field_error_message(error)),
          else: socket
    end
  end

  # The fields a condition on `field` may name: the known ones before it in
  # form order (#2262).
  defp condition_targets(field, fields) do
    fields
    |> Logic.sort()
    |> Enum.take_while(&(&1.id != field.id))
    |> Logic.input_fields()
  end

  defp insert_after(ids, target, new_id),
    do: Enum.flat_map(ids, &if(&1 == target, do: [&1, new_id], else: [&1]))

  defp actor_opts(socket),
    do: [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

  # `all_fields` keeps every row, a type this release doesn't know included,
  # so a new or copied field never takes its name or position; `fields` is
  # what the builder shows and edits (#2262).
  defp reload_fields(socket) do
    all = CMS.form_fields_for!(socket.assigns.form.id, actor_opts(socket))

    fields = KilnCMS.Forms.known_fields(all)

    socket
    |> assign(:all_fields, all)
    |> assign(:fields, fields)
    |> assign_uploads_off()
  end

  # Why this form can't take files now (#2263), asked only for a form that
  # has a file field; nil when it can. Asked again whenever the fields or the
  # form's own settings (its human check) change.
  defp assign_uploads_off(socket) do
    fields = socket.assigns[:fields] || []

    reason =
      if Enum.any?(fields, &Uploads.file_field?/1),
        do: Uploads.form_off_reason(socket.assigns.form)

    assign(socket, :uploads_off, reason)
  end

  # For the builder alone: the public form says only that it is closed.
  defp uploads_off_text(:no_scanner),
    do: gettext("File uploads are off: no malware scanner is set up.")

  defp uploads_off_text(:no_pdf_tool),
    do: gettext("File uploads are off: the server can't clean PDFs (qpdf is missing or too old).")

  defp uploads_off_text(:no_private_storage),
    do: gettext("File uploads are off: the site's storage has no private area.")

  # The form's own reason: a file is read only after a passed human check.
  defp uploads_off_text(:no_human_check),
    do: gettext("File uploads are off: file uploads need a human check on this form.")

  defp megabytes(bytes), do: div(bytes, 1_000_000)

  defp reload_submissions(socket) do
    submissions =
      CMS.recent_form_submissions!(
        socket.assigns.form.id,
        %{status: socket.assigns.status_filter},
        actor_opts(socket)
      )

    socket
    |> assign(:submissions, submissions)
    |> assign(
      :entry_files,
      FormEntryFiles.for_entries(
        socket.assigns.form.id,
        Enum.map(submissions, & &1.id),
        socket.assigns.actor,
        socket.assigns.current_org.id
      )
    )
    |> assign(:entries_pending, false)
    |> assign(:accepted_count, accepted_count(socket))
    |> assign(:held_wrong_host, held_wrong_host(socket))
  end

  defp entry_file(entry_files, submission, key), do: get_in(entry_files, [submission.id, key])

  # An entry's files that none of its values stands for: the key they were
  # stored under was renamed in the entry since.
  defp unlisted_files(entry_files, submission) do
    data = if is_map(submission.data), do: submission.data, else: %{}

    entry_files
    |> Map.get(submission.id, %{})
    |> Enum.reject(fn {key, _file} -> Map.has_key?(data, key) end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  @held_count_cap 1000

  defp held_count_cap, do: @held_count_cap

  # Spam entries held because their check was solved on a host the form's keys
  # don't cover (#2503): the sign of a headless site missing from
  # `CHALLENGE_HOSTNAMES`, whose every submission lands here and is deleted
  # with the rest of Spam. A refused read counts none. Such a site sends every
  # submission here, so the read stops past `@held_count_cap` ids and the
  # notice says "more than" that many.
  defp held_wrong_host(socket) do
    opts =
      Keyword.put(actor_opts(socket), :query,
        filter: [challenge: :wrong_host],
        select: [:id],
        limit: @held_count_cap + 1
      )

    case CMS.export_form_submissions(socket.assigns.form.id, %{status: :spam}, opts) do
      {:ok, held} -> length(held)
      {:error, _error} -> 0
    end
  end

  # Read as the admin, with `authorize_with: :error`: a refused read would
  # answer "no row", which means "forever", and the Entries tab would then say
  # entries are kept when they are not.
  defp site_retention(actor, org) do
    case CMS.list_form_retention_settings(
           actor: actor,
           tenant: org,
           authorize_with: :error
         ) do
      {:ok, []} -> {:ok, nil}
      {:ok, [%{retention_days: days} | _rest]} -> {:ok, days}
      _unreadable -> :error
    end
  end

  # How long this form keeps entries (#2265): `{:ok, days}` (nil = forever),
  # or `:error` when it follows a site default that couldn't be read.
  defp form_retention(%{retention_days: nil}, :error), do: :error

  defp form_retention(form, site_retention),
    do: {:ok, Retention.effective_days(form, elem_or_nil(site_retention))}

  defp elem_or_nil({:ok, days}), do: days
  defp elem_or_nil(:error), do: nil

  defp retention_job_off_text,
    do:
      gettext(
        "The daily job that deletes entries is turned off on this server, so no entries are deleted until it is turned back on."
      )

  defp deleted_on(inserted_at, days) do
    case Retention.deletes_at(inserted_at, days) do
      nil -> nil
      at -> Calendar.strftime(at, "%Y-%m-%d")
    end
  end

  # What `max_entries` counts (#2264), only for a form that has the limit.
  defp accepted_count(%{assigns: %{form: %{max_entries: nil}}}), do: nil

  defp accepted_count(socket) do
    opts = Keyword.put(actor_opts(socket), :load, [:accepted_submission_count])

    case CMS.get_form(socket.assigns.form.id, opts) do
      {:ok, form} -> form.accepted_submission_count
      {:error, _error} -> nil
    end
  end

  # Persist a full id ordering as 0-based positions, all or nothing (#2717):
  # a refused write used to be discarded, leaving half the order saved and no
  # message.
  defp apply_order(socket, order) do
    case FieldOrder.reorder(socket.assigns.fields, order, actor_opts(socket)) do
      :ok -> socket
      {:error, error} -> refuse_order(socket, error)
    end
  end

  # Sortable has already moved the cards in the browser. The rolled-back
  # field list equals the one already assigned, so LiveView would send no
  # diff and the canvas would keep showing the unsaved order; a new canvas id
  # replaces the node (and remounts the hook) with the saved one.
  defp refuse_order(socket, {:field, field, error}) do
    socket
    |> update(:canvas_rev, &(&1 + 1))
    |> put_flash(
      :error,
      gettext(
        "Couldn't save the new order, so nothing was moved. Fix the field “%{name}” and try again: %{reason}",
        name: field.name,
        reason: field_error_message(error)
      )
    )
  end

  defp refuse_order(socket, {:conditions, field, target}) do
    socket
    |> update(:canvas_rev, &(&1 + 1))
    |> put_flash(
      :error,
      gettext("Couldn't save the new order, so nothing was moved: %{reason}",
        reason: KilnCMS.CMS.Validations.FormFieldCondition.order_message(field, target)
      )
    )
  end

  defp refuse_order(socket, {:autoresponder, field}) do
    socket
    |> update(:canvas_rev, &(&1 + 1))
    |> put_flash(
      :error,
      gettext("Couldn't save the new order, so nothing was moved: %{reason}",
        reason: AutoresponderFieldInUse.not_first_message(field)
      )
    )
  end

  defp refuse_order(socket, error) do
    socket
    |> update(:canvas_rev, &(&1 + 1))
    |> put_flash(
      :error,
      gettext("Couldn't save the new order, so nothing was moved: %{reason}",
        reason: ash_error_message(error, labels: field_labels())
      )
    )
  end

  # The first free `step_N` from `n` up (#2266).
  defp page_break_name(n, fields) do
    taken = MapSet.new(fields, & &1.name)

    Enum.find(Stream.iterate(n, &(&1 + 1)), &(not MapSet.member?(taken, "step_#{&1}")))
    |> then(&"step_#{&1}")
  end

  defp next_position([]), do: 0
  defp next_position(fields), do: Enum.max_by(fields, & &1.position).position + 1

  # Options-panel params → update attrs. Options arrive newline-separated (only
  # while the textarea is rendered, i.e. the field is a select/radio/checkboxes).
  # The panel posts the inputs of the field's OLD type along with the new
  # `field_type`, so a type change drops what the new type can't carry
  # (range, default, options, placeholder) and seeds starter options when it
  # becomes a choice type — otherwise e.g. number -> rating would save a
  # `step` a rating rejects.
  defp field_params(params, field) do
    params = Map.drop(params, ["id", "_target"])

    params =
      case Map.fetch(params, "options") do
        {:ok, raw} ->
          Map.put(
            params,
            "options",
            raw |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
          )

        :error ->
          params
      end

    new_type = params["field_type"]

    if new_type in [nil, Atom.to_string(field.field_type)],
      do: params,
      else: retype_params(params, field, new_type)
  end

  defp retype_params(params, field, new_type) do
    entry = Enum.find(palette(), &(Atom.to_string(&1.type) == new_type))
    type = entry && entry.type

    params
    |> Map.merge(%{
      "min_value" => nil,
      "max_value" => nil,
      "step" => nil,
      "no_past" => "false",
      "earliest_date" => nil,
      "latest_date" => nil,
      "earliest_time" => nil,
      "latest_time" => nil,
      "slot_minutes" => nil,
      "default_value" => nil,
      "options" => retyped_options(type, params["options"] || field.options)
    })
    |> then(fn params ->
      if no_placeholder?(type), do: Map.put(params, "placeholder", nil), else: params
    end)
    |> then(fn params ->
      # A hidden field takes no condition (#2262): it goes with the retype,
      # rather than refusing it over a rule the admin isn't editing.
      if type == :hidden,
        do: Map.merge(params, %{"required" => "false", "condition" => nil}),
        else: params
    end)
  end

  defp retyped_options(type, options) when type in @choice_types,
    do: if(options in [nil, []], do: starter_options(), else: options)

  # A non-choice type keeps the stored options (the renderer and validation
  # ignore them), so switching back to a choice type restores the list instead
  # of reseeding it.
  defp retyped_options(_type, options), do: options || []

  # Opening, switching or closing the options panel starts it clean: a
  # refused value, its error and the last save's status belong to the field
  # they were typed for.
  defp select_field(socket, id) do
    socket
    |> assign(:selected_id, id)
    # Values the admin typed that were refused, by input key — rendered in
    # place of the stored value so a refusal never erases what was typed.
    |> assign(:field_draft, %{})
    # Inline error messages, by input key.
    |> assign(:field_errors, %{})
    # The panel's status line ("Saved.") and, after a rename, what it meant
    # for the form's entries and its autoresponder (one line each). The
    # notices stay until the next save that changes something.
    |> assign(:field_status, nil)
    |> assign(:field_notices, [])
    # The rename whose entries the panel offers to rewrite (#2344), or nil.
    |> assign(:pending_key_rename, nil)
    |> assign_condition(id)
  end

  # The conditional-logic rows for field `id` (#2262), from what is stored.
  defp assign_condition(socket, id) do
    field = id && Enum.find(socket.assigns[:fields] || [], &(&1.id == id))

    socket
    |> assign(:condition_state, FormConditionsBuilder.new(field))
    |> assign(:condition_status, nil)
  end

  # The inputs that render their own errors (`<.setting_errors>` below).
  @error_slots ~w(label name field_type options placeholder default_value help_text min_value max_value step condition
                  no_past earliest_date latest_date earliest_time latest_time slot_minutes)

  defp edited_params(params, ["field", key]) when is_map_key(@field_keys, key),
    do: Map.take(params, [key])

  defp edited_params(params, _target), do: Map.take(params, Map.keys(@field_keys))

  # The two ends of a range. Moving a range past its old end refuses the first
  # end changed, which stays on screen as a draft. The second end's save takes
  # that draft with it, so what the panel shows is what is stored.
  @range_ends %{
    "earliest_date" => "latest_date",
    "latest_date" => "earliest_date",
    "earliest_time" => "latest_time",
    "latest_time" => "earliest_time"
  }

  defp with_held_ends(params, draft) do
    ends = for key <- Map.keys(params), other = @range_ends[key], do: other
    Map.merge(Map.take(draft, ends), params)
  end

  defp save_field(socket, field, params) do
    params = with_held_ends(params, socket.assigns.field_draft)
    keys = Map.keys(params)

    case CMS.update_form_field(field, field_params(params, field), actor_opts(socket)) do
      {:ok, updated} ->
        # A new type changes which inputs exist (the options textarea is
        # select-only), so a draft or error held for one of them would come
        # back stale if the type switched back; drop them all.
        cleared = if "field_type" in keys, do: :all, else: keys

        socket
        |> assign(:field_draft, drop_keys(socket.assigns.field_draft, cleared))
        |> assign(:field_errors, drop_keys(socket.assigns.field_errors, cleared))
        |> note_saved(field, updated, keys)
        |> reload_fields()
        |> note_missing_options(field, updated, keys)
        |> then(&if("field_type" in keys, do: assign_condition(&1, field.id), else: &1))

      {:error, error} ->
        {slotted, unslotted} = Map.split(input_errors(error), @error_slots)

        # The typed values stay on screen beside the errors an input shows.
        socket =
          if slotted == %{},
            do: socket,
            else:
              socket
              |> assign(:field_draft, Map.merge(socket.assigns.field_draft, params))
              |> assign(
                :field_errors,
                socket.assigns.field_errors |> Map.drop(keys) |> Map.merge(slotted)
              )
              |> assign(:field_status, nil)

        # An error no input shows (a policy refusal, or an attribute without
        # an error slot such as width) must not vanish: say it in the flash.
        if slotted == %{} or unslotted != %{},
          do: put_flash(socket, :error, field_error_message(error)),
          else: socket
    end
  end

  defp drop_keys(_map, :all), do: %{}
  defp drop_keys(map, keys), do: Map.drop(map, keys)

  # Only a save that changed something says "Saved." — a debounce that sent
  # the value already stored is not news, and leaves the notices of an
  # earlier rename in place. A save that changed something else clears them.
  defp note_saved(socket, field, updated, keys) do
    changed? =
      Enum.any?(keys, fn key ->
        attribute = Map.fetch!(@field_keys, key)
        Map.get(updated, attribute) != Map.get(field, attribute)
      end)

    cond do
      !changed? ->
        socket

      updated.name != field.name ->
        socket
        |> assign(:field_status, gettext("Saved."))
        |> note_rename(field.name, updated.name, updated)

      true ->
        socket
        |> assign(:field_status, gettext("Saved."))
        |> assign(:field_notices, [])
        |> assign(:pending_key_rename, nil)
    end
  end

  # What a rename meant beyond the field itself, said at the moment it
  # happens. One read of the form (as the admin) serves both lines, and becomes
  # `@form`: the rename rewrote the autoresponder's tokens in the stored
  # template (#2343), and a Confirmations tab still holding the old text would
  # show — and on its next save write back — a token for a field that no
  # longer exists.
  defp note_rename(socket, old_name, new_name, updated) do
    case CMS.get_form(socket.assigns.form.id, actor_opts(socket)) do
      {:ok, form} ->
        # An unsaved subject or body is rewritten too: it holds the template's
        # old tokens, for the same reason. See `rename_token_drafts/5`.
        {socket, drafts_rewritten?} =
          rename_token_drafts(socket, socket.assigns.form, form, old_name, new_name)

        entries = count_old_key(socket, form.id, old_name)

        notices = [
          entries_notice(entries, old_name),
          autoresponder_notice(socket.assigns.form, form, old_name, new_name),
          if(drafts_rewritten?,
            do: gettext("Your unsaved autoresponder text now uses [field:%{new}].", new: new_name)
          ),
          conditions_notice(updated, new_name)
        ]

        socket
        |> assign(:form, form)
        |> assign(:field_notices, Enum.reject(notices, &is_nil/1))
        |> assign(:pending_key_rename, pending_key_rename(entries, updated, old_name))

      {:error, _error} ->
        socket
        |> assign(:field_notices, [])
        |> assign(:pending_key_rename, nil)
    end
  end

  # What the panel's "Rename the key in these entries" button (#2344) acts on:
  # the rename just saved, kept here so the click carries no names a stale or
  # forged event could swap. Offered only with a count to show.
  defp pending_key_rename(count, updated, old_name) when is_integer(count) and count > 0,
    do: %{field_id: updated.id, from: old_name, to: updated.name, count: count}

  defp pending_key_rename(_none_or_refused, _updated, _old_name), do: nil

  # Entries already received are keyed by the name they were submitted under;
  # a rename does not rewrite them. Said only when entries carry the old key
  # (#2345), counted by key name, so spam and the entries of a deleted field
  # of the same name count too. No line when the count is refused: the claim
  # is never made without it.
  defp count_old_key(socket, form_id, old_name) do
    case CMS.count_form_submissions_with_key(form_id, old_name, actor_opts(socket)) do
      {:ok, count} when is_integer(count) -> count
      _refused -> nil
    end
  end

  defp entries_notice(count, old_name) when is_integer(count) and count > 0 do
    ngettext(
      "%{count} entry already received keeps the old key “%{old}”.",
      "%{count} entries already received keep the old key “%{old}”.",
      count,
      old: old_name
    )
  end

  defp entries_notice(_none_or_refused, _old_name), do: nil

  # The conditions a rename carried along (#2262,
  # `Changes.RewriteConditionReferences`), by the labels of their fields.
  defp conditions_notice(updated, new_name) do
    case updated.__metadata__[:condition_rewrites] do
      [_ | _] = labels ->
        gettext("Conditions on %{fields} now use %{name}.",
          fields: Enum.map_join(labels, ", ", &"“#{&1}”"),
          name: new_name
        )

      _none ->
        nil
    end
  end

  # Options that changed so that later fields' conditions test values this
  # field no longer offers (#3484). The save is never refused for it: the
  # options save as they are typed, and retyping one is a remove and an add.
  # Each options save that changed them says it afresh (`note_saved/4` has
  # just cleared the notices), so retyping the option back takes it away.
  defp note_missing_options(socket, field, updated, keys) do
    if "options" in keys and updated.options != field.options,
      do: add_notice(socket, missing_options_notice(socket.assigns.fields, updated)),
      else: socket
  end

  defp missing_options_notice(fields, updated) do
    missing =
      for dependent <- Logic.sort(fields),
          {target, value} <-
            Logic.missing_options(dependent, condition_targets(dependent, fields)),
          target.id == updated.id,
          do: {dependent.label, to_string(value)}

    if missing != [] do
      gettext("The conditions of %{fields} test %{options}, which this field no longer offers.",
        fields: missing |> Enum.map(&elem(&1, 0)) |> quoted_list(),
        options: missing |> Enum.map(&elem(&1, 1)) |> quoted_list()
      )
    end
  end

  defp add_notice(socket, nil), do: socket

  defp add_notice(socket, notice),
    do: assign(socket, :field_notices, socket.assigns.field_notices ++ [notice])

  defp quoted_list(items), do: items |> Enum.uniq() |> Enum.map_join(", ", &"“#{&1}”")

  # Whether or not the form has entries: told by the template itself changing.
  defp autoresponder_notice(before, form, old_name, new_name) do
    if {before.autoresponder_subject, before.autoresponder_body} !=
         {form.autoresponder_subject, form.autoresponder_body} do
      gettext("The autoresponder now uses [field:%{new}] where it used [field:%{old}].",
        old: old_name,
        new: new_name
      )
    end
  end

  # A refused update as `%{input_key => [message]}`, through AshPhoenix's own
  # error protocol and `translate_error/1` (as the content editor does). The
  # `[:form_id, :name]` identity reports on `form_id`, which no input edits —
  # the name is what collided. Errors with no field (a policy refusal) map to
  # nothing and fall back to the flash.
  defp input_errors(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.flat_map(&field_error/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp field_error(error) do
    if AshPhoenix.FormData.Error.impl_for(error) do
      error
      |> AshPhoenix.FormData.Error.to_form_error()
      |> List.wrap()
      |> Enum.flat_map(fn
        {field, message, vars} when not is_nil(field) and is_binary(message) ->
          [{input_key(field), translate_error({message, error_vars(vars)})}]

        _other ->
          []
      end)
    else
      []
    end
  end

  defp input_key(:form_id), do: "name"
  defp input_key(field), do: to_string(field)

  defp error_vars(vars) when is_list(vars), do: vars
  defp error_vars(vars) when is_map(vars), do: Map.to_list(vars)
  defp error_vars(_vars), do: []

  # What an input shows: the refused value while one is held, else the stored one.
  defp shown(draft, key, stored), do: Map.get(draft, key, stored)

  defp invalid(errors, key), do: if(Map.has_key?(errors, key), do: "true")

  # What a default value does for the types where the bare input doesn't say
  # (#2269): the public form pre-selects only an exact option match, and a
  # rating only a whole star count (`BlockComponents.public_form_field/1`).
  defp default_value_hint(:boolean), do: gettext("Use \"true\" to pre-check the box.")

  defp default_value_hint(type) when type in [:select, :radio],
    do: gettext("Must match one of the options exactly to pre-select it.")

  defp default_value_hint(:checkboxes),
    do: gettext("Must match one of the options exactly; that one box starts checked.")

  defp default_value_hint(:rating),
    do: gettext("A whole number of stars, from 1 to the maximum, to pre-select that rating.")

  defp default_value_hint(:time),
    do: gettext("A 24-hour time, like 14:30, to fill it in.")

  defp default_value_hint(:datetime),
    do: gettext("A date and a 24-hour time, like 2026-12-01T14:30, to fill them in.")

  defp default_value_hint(_type), do: nil

  # Why a stored default pre-selects nothing (#2718), for the settings panel
  # of a field an older release saved it on; nil when it does.
  defp unmatched_default_note(field) do
    cond do
      FormFieldConfig.default_value_matches?(field) ->
        nil

      field.field_type == :rating ->
        gettext(
          "Default matches no rating: “%{value}” pre-selects nothing. Use a whole number of stars from 1 to %{max}, or clear it.",
          value: field.default_value,
          max: FormFieldConfig.rating_stars(field.max_value)
        )

      true ->
        gettext(
          "Default matches no option: “%{value}” pre-selects nothing. Change it to one of the options, spelled exactly, or clear it.",
          value: field.default_value
        )
    end
  end

  # `hint_ids`: one id or a list of them (a `nil` in it is skipped).
  defp described_by(errors, key, hint_ids \\ nil) do
    ids = List.wrap(hint_ids) ++ [Map.has_key?(errors, key) && "fs-#{key}-error"]

    case Enum.filter(ids, &is_binary/1) do
      [] -> nil
      ids -> Enum.join(ids, " ")
    end
  end

  # One submission's data split for the Entries tab: values under a current
  # field's name, in canvas order, and keys no current field has — left by a
  # renamed or removed field, shown raw rather than passed off as current.
  defp entry_rows(data, fields) when is_map(data) do
    names = MapSet.new(fields, & &1.name)
    current = for field <- fields, Map.has_key?(data, field.name), do: {field, data[field.name]}

    orphaned =
      data |> Enum.reject(fn {key, _value} -> key in names end) |> Enum.sort_by(&elem(&1, 0))

    {current, orphaned}
  end

  # A field write the builder refuses: the shared formatter (#3275) with the
  # builder's own sentence for a policy refusal.
  defp field_error_message(error) do
    ash_error_message(error,
      forbidden: gettext("You don't have permission to edit form fields."),
      labels: field_labels()
    )
  end

  defp notify_contents_options do
    default =
      if NotificationContents.include_by_default?(),
        do: gettext("This installation's default (the submitted answers)"),
        else: gettext("This installation's default (only a link to the form's entries)")

    [
      {default, "default"},
      {gettext("The submitted answers"), "include"},
      {gettext("Only a link to the form's entries in Kiln"), "omit"}
    ]
  end

  # Whether the choice the select shows leaves the answers out.
  defp omits_answers?("omit"), do: true
  defp omits_answers?("default"), do: not NotificationContents.include_by_default?()
  defp omits_answers?(_choice), do: false

  # Whether the confirmation mail copies answers into itself, as saved. One
  # goes out only on a form with an email field (`Autoresponder.eligible?/3`).
  defp mails_answers_to_submitter?(%{autoresponder_enabled: true} = form, fields) do
    Enum.any?(fields, &(&1.field_type == :email)) and
      Autoresponder.repeats_answers?(form, fields)
  end

  defp mails_answers_to_submitter?(_form, _fields), do: false

  @doc false
  # A form field's attributes as the field settings label them (#3865), for a
  # flash about a refused one. The Forms page names them too, when a field
  # can't be duplicated.
  @spec field_labels() :: %{atom() => String.t()}
  def field_labels do
    %{
      label: gettext("Label"),
      name: gettext("Machine name"),
      # A field's name is unique per form, and that collision reports on
      # `form_id`.
      form_id: gettext("Machine name"),
      field_type: gettext("Type"),
      width: gettext("Width"),
      required: gettext("Required"),
      options: gettext("Options"),
      min_value: gettext("Min"),
      max_value: gettext("Max"),
      step: gettext("Step"),
      no_past: gettext("No past dates"),
      earliest_date: gettext("Earliest date"),
      latest_date: gettext("Latest date"),
      earliest_time: gettext("Earliest time"),
      latest_time: gettext("Latest time"),
      slot_minutes: gettext("Slot length (minutes)"),
      placeholder: gettext("Placeholder"),
      default_value: gettext("Default value"),
      help_text: gettext("Help text"),
      condition: gettext("Conditional logic")
    }
  end

  defp autoresponder_token_hint(form, fields) do
    Autoresponder.definitions(fields, form.name || "", false)
    |> Kiln.Tokens.names()
    |> Enum.map_join(", ", &"[#{&1}]")
  end

  # The tokens of the saved subject and body that are sent empty because this
  # email never repeats their field, for the notice; `nil` when there are none.
  defp withheld_token_list(form, fields) do
    case Autoresponder.withheld_tokens(form, fields) do
      [] -> nil
      tokens -> Enum.map_join(tokens, ", ", &"[#{&1}]")
    end
  end

  defp tab_label(:fields), do: gettext("Fields")
  defp tab_label(:general), do: gettext("General")
  defp tab_label(:notifications), do: gettext("Notifications")
  defp tab_label(:confirmations), do: gettext("Confirmations")
  defp tab_label(:embed), do: gettext("Embed")
  defp tab_label(:entries), do: gettext("Entries")

  # Why the tab's last save was refused by `check_unchanged/3`, by its Save.
  attr :conflicts, :map, required: true
  attr :tab, :atom, required: true

  defp draft_conflict(assigns) do
    ~H"""
    <p
      :if={@conflicts[@tab]}
      id={"form-#{@tab}-conflict"}
      role="alert"
      class="flex items-start gap-1 text-sm text-error"
    >
      <.icon name="hero-exclamation-circle" class="mt-0.5 size-4 shrink-0" />{@conflicts[@tab]}
    </p>
    """
  end

  # An options-panel input's inline errors, under it; `id` matches the
  # input's `aria-describedby` (see `described_by/3`).
  attr :key, :string, required: true
  attr :errors, :map, required: true

  defp setting_errors(assigns) do
    ~H"""
    <div :if={Map.has_key?(@errors, @key)} id={"fs-#{@key}-error"} class="mt-1 space-y-0.5">
      <p :for={message <- @errors[@key]} class="flex items-start gap-1 text-xs text-error">
        <.icon name="hero-exclamation-circle" class="mt-px size-4 shrink-0" />{message}
      </p>
    </div>
    """
  end

  # A conditional field's canvas card says so (#2262). A rule that can't
  # apply (it names a field that is gone or now after it, or its action is
  # one this release doesn't know) is flagged: the public form shows that
  # field always. So is one that tests an option its field no longer offers
  # (#3484): that test is now always false (`neq`: always true).
  attr :field, :map, required: true
  attr :fields, :list, required: true

  defp condition_badge(assigns) do
    stored = Logic.stored(assigns.field)
    targets = condition_targets(assigns.field, assigns.fields)
    earlier = MapSet.new(targets, & &1.name)
    applies? = stored != nil and Logic.effective(assigns.field, earlier) != nil

    assigns =
      assign(assigns,
        stored: stored,
        applies?: applies?,
        gone?: applies? and Logic.missing_options(assigns.field, targets) != []
      )

    ~H"""
    <p
      :if={@applies? and !@gone?}
      id={"canvas-field-condition-#{@field.id}"}
      class="mt-1 flex items-center gap-1 text-xs font-medium text-base-content/70"
    >
      <.icon name="hero-arrows-right-left" class="size-3.5 shrink-0" />
      {if @stored.action == :hide, do: gettext("Hidden when…"), else: gettext("Shown when…")}
    </p>
    <p
      :if={@stored && !@applies?}
      id={"canvas-field-condition-#{@field.id}"}
      class="mt-1 flex items-center gap-1 text-xs font-medium text-warning-ink"
    >
      <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0" />
      {gettext("Condition can't apply: the field is always shown")}
    </p>
    <p
      :if={@gone?}
      id={"canvas-field-condition-#{@field.id}"}
      class="mt-1 flex items-center gap-1 text-xs font-medium text-warning-ink"
    >
      <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0" />
      {gettext("Condition tests an option that's gone")}
    </p>
    """
  end

  # One value of an entry. A file field's value is its file's name (#2263):
  # with the file's row, which only a site admin's read returns, the name is a
  # link that saves the file. Never a preview: a stranger sent it.
  attr :value, :any, required: true
  attr :file, :map, default: nil

  defp entry_value(assigns) do
    ~H"""
    <a
      :if={@file}
      href={~p"/editor/forms/#{@file.form_id}/entries/#{@file.form_submission_id}/files/#{@file.id}"}
      download
      class="link inline-flex items-center gap-1 text-primary-ink"
    >
      <.icon name="hero-paper-clip" class="size-3.5 shrink-0" />
      {KilnCMS.Forms.display_value(@value)}
      <span class="sr-only">{gettext("(download)")}</span>
    </a>
    <span :if={!@file}>{KilnCMS.Forms.display_value(@value)}</span>
    """
  end

  # What an admin has to know about a file upload field (#2263), and why the
  # site can't take files when it can't.
  attr :uploads_off, :atom, default: nil

  defp file_field_notes(assigns) do
    ~H"""
    <div id="fs-file-notes" class="space-y-1.5">
      <p
        :if={@uploads_off}
        id="fs-file-uploads-off"
        role="note"
        class="flex items-start gap-1 text-xs text-warning-ink"
      >
        <.icon name="hero-exclamation-triangle" class="mt-px size-4 shrink-0" />
        <span>{uploads_off_text(@uploads_off)} {uploads_off_effect()}</span>
      </p>
      <p id="fs-file-limits" class="text-xs text-base-content/70">
        {gettext(
          "One file per field: PDF, Word, Excel, PowerPoint or an image. Up to %{file} MB per file and %{total} MB for all the files of one submission.",
          file: megabytes(Uploads.max_bytes()),
          total: megabytes(Uploads.max_total_bytes())
        )}
      </p>
      <p class="text-xs text-base-content/70">
        {gettext("A signed PDF loses its signature: its metadata is removed.")}
      </p>
      <p class="text-xs text-base-content/70">
        {gettext("Word, Excel and PowerPoint files keep their author and company names.")}
      </p>
      <p class="text-xs text-base-content/70">
        {gettext(
          "Not available to API (headless) submissions: a form with a required file field can't be submitted through the API."
        )}
      </p>
      <p class="text-xs text-base-content/70">
        {gettext(
          "During an upgrade, add file fields only once every server runs the new release: an older one skips the field."
        )}
      </p>
    </div>
    """
  end

  defp uploads_off_effect,
    do:
      gettext(
        "While they are off, a form with a required file field is closed, and an optional file field is not shown."
      )

  # The field settings' "Conditional logic" section (#2262): show or hide the
  # field, all/any, and one row per test. Its own form, so its events never
  # reach `update_field`. Rows name only `targets`, the fields before it.
  attr :field, :map, required: true
  attr :targets, :list, required: true
  attr :state, :map, required: true
  attr :errors, :map, required: true
  attr :status, :string, default: nil

  defp condition_settings(assigns) do
    assigns =
      assign(assigns,
        dangling?: FormConditionsBuilder.dangling?(assigns.field, assigns.targets),
        present?: FormConditionsBuilder.present?(assigns.state),
        missing: Logic.missing_options(assigns.field, assigns.targets)
      )

    ~H"""
    <section
      id={"field-condition-#{@field.id}"}
      aria-labelledby="fs-condition-title"
      class="space-y-2 border-t border-base-content/10 pt-3 text-sm"
    >
      <h3 id="fs-condition-title" class="font-medium">{gettext("Conditional logic")}</h3>

      <p :if={!@present? and @targets == []} class="text-xs text-base-content/70">
        {gettext("Conditions use the answers to earlier fields. Add a field above this one first.")}
      </p>

      <button
        :if={!@present? and @targets != []}
        type="button"
        phx-click="add_condition"
        phx-value-id={@field.id}
        class="btn btn-sm btn-default"
      >
        <.icon name="hero-plus" class="size-4" />
        {gettext("Add a condition")}
      </button>

      <p :if={@targets != []} id="fs-condition-public-hint" class="text-xs text-base-content/70">
        {gettext("Anyone can read these values in the page's source, so never test for a secret.")}
      </p>

      <div :if={@missing != []} id="fs-condition-options-note" class="space-y-1">
        <p
          :for={{target, value} <- @missing}
          class="flex items-start gap-1 text-xs text-warning-ink"
        >
          <.icon name="hero-exclamation-triangle" class="mt-px size-4 shrink-0" />
          {gettext(
            "%{field} no longer has the option %{option}, so this test can't match it. Choose another value or remove the test.",
            field: "“#{target.label}”",
            option: "“#{value}”"
          )}
        </p>
      </div>

      <div :if={@state.nested? or @dangling?} id="fs-condition-note" class="space-y-2">
        <p class="flex items-start gap-1 text-xs text-warning-ink">
          <.icon name="hero-exclamation-triangle" class="mt-px size-4 shrink-0" />
          {if @dangling?,
            do:
              gettext(
                "This condition names a field that isn't before this one any more, so the field is always shown."
              ),
            else: gettext("This condition was set up outside the builder and can't be edited here.")}
        </p>
      </div>

      <form
        :if={@state.rows != [] and !@state.nested? and !@dangling?}
        id={"field-condition-form-#{@field.id}"}
        phx-change="update_condition"
        data-writes-at-once
        phx-auto-recover="ignore"
        class="space-y-2"
      >
        <input type="hidden" name="field_id" value={@field.id} />
        <div class="grid grid-cols-2 gap-2">
          <div>
            <label for="fs-condition-action" class="text-xs font-medium">{gettext("Action")}</label>
            <select id="fs-condition-action" name="condition[action]" class="field-select mt-1 w-full">
              <option value="show" selected={@state.action == "show"}>
                {gettext("Show this field")}
              </option>
              <option value="hide" selected={@state.action == "hide"}>
                {gettext("Hide this field")}
              </option>
            </select>
          </div>
          <div>
            <label for="fs-condition-mode" class="text-xs font-medium">{gettext("When")}</label>
            <select id="fs-condition-mode" name="condition[mode]" class="field-select mt-1 w-full">
              <option value="all" selected={@state.mode == "all"}>
                {gettext("all of these match")}
              </option>
              <option value="any" selected={@state.mode == "any"}>
                {gettext("any of these match")}
              </option>
            </select>
          </div>
        </div>

        <fieldset
          :for={{row, index} <- Enum.with_index(@state.rows)}
          id={"fs-condition-row-#{index}"}
          class="space-y-1 rounded border border-base-300 p-2"
        >
          <legend class="sr-only">{gettext("Condition %{n}", n: index + 1)}</legend>
          <% target = Enum.find(@targets, &(&1.name == row["field"])) %>
          <label for={"fs-condition-field-#{index}"} class="sr-only">{gettext("Field")}</label>
          <select
            id={"fs-condition-field-#{index}"}
            name={"condition[rows][#{index}][field]"}
            class="field-select w-full"
          >
            <option :for={t <- @targets} value={t.name} selected={t.name == row["field"]}>
              {t.label}
            </option>
          </select>
          <div class="flex items-center gap-2">
            <label for={"fs-condition-op-#{index}"} class="sr-only">{gettext("Test")}</label>
            <select
              id={"fs-condition-op-#{index}"}
              name={"condition[rows][#{index}][op]"}
              class="field-select min-w-0 flex-1"
            >
              <option
                :for={op <- FormConditionsBuilder.ops_for(target && target.field_type)}
                value={op}
                selected={op == row["op"]}
              >
                {op_label(op)}
              </option>
            </select>
            <button
              type="button"
              phx-click="remove_condition_row"
              phx-value-id={@field.id}
              phx-value-index={index}
              aria-label={gettext("Remove condition %{n}", n: index + 1)}
              class="p-1 text-base-content/70 hover:text-error"
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
          <.condition_value
            :if={row["op"] not in ["empty", "not_empty"]}
            index={index}
            row={row}
            target={target}
          />
        </fieldset>
      </form>

      <.setting_errors key="condition" errors={@errors} />

      <div :if={@present?} class="flex flex-wrap items-center gap-2">
        <button
          :if={!@state.nested? and !@dangling?}
          type="button"
          phx-click="add_condition"
          phx-value-id={@field.id}
          class="btn btn-sm btn-default"
        >
          <.icon name="hero-plus" class="size-4" />
          {gettext("Add another")}
        </button>
        <button
          type="button"
          phx-click="clear_condition"
          phx-value-id={@field.id}
          class="btn btn-sm btn-default"
        >
          {gettext("Remove condition")}
        </button>
      </div>

      <p id="fs-condition-status" role="status" aria-live="polite" class="text-xs text-success-ink">
        {@status}
      </p>
    </section>
    """
  end

  # A condition row's value: the target's options for a choice field,
  # Checked/Unchecked for a checkbox, else free text. A stored value the
  # choice field no longer offers (#3484) stays selected, marked removed, so
  # the next change to the rule doesn't quietly swap in the first option.
  attr :index, :integer, required: true
  attr :row, :map, required: true
  attr :target, :map, default: nil

  defp condition_value(assigns) do
    value = assigns.row["value"]
    options = (assigns.target && assigns.target.options) || []

    # `unlisted?`: no option has exactly this value, so the select needs one
    # of its own to keep it. `removed?`: no option matches it the way the
    # runtime and `Logic.missing_options/2` compare (trimmed, numbers by
    # value), so it is labelled gone; a stored " Other" is kept, not flagged.
    unlisted? = assigns.target != nil and value not in [nil, ""] and value not in options

    assigns =
      assign(assigns,
        unlisted?: unlisted?,
        removed?: unlisted? and not Enum.any?(options, &Conditions.value_matches?(&1, value))
      )

    ~H"""
    <label for={"fs-condition-value-#{@index}"} class="sr-only">{gettext("Value")}</label>
    <%= cond do %>
      <% @target && @target.field_type == :boolean -> %>
        <select
          id={"fs-condition-value-#{@index}"}
          name={"condition[rows][#{@index}][value]"}
          class="field-select w-full"
        >
          <option value="true" selected={@row["value"] == "true"}>{gettext("Checked")}</option>
          <option value="false" selected={@row["value"] == "false"}>{gettext("Unchecked")}</option>
        </select>
      <% @target && @target.field_type in [:select, :radio, :checkboxes] and
           @row["op"] in ["eq", "neq"] -> %>
        <select
          id={"fs-condition-value-#{@index}"}
          name={"condition[rows][#{@index}][value]"}
          class="field-select w-full"
        >
          <option :if={@unlisted?} value={@row["value"]} selected>
            {if @removed?,
              do: gettext("%{option} (removed)", option: @row["value"]),
              else: @row["value"]}
          </option>
          <option :for={opt <- @target.options} value={opt} selected={opt == @row["value"]}>
            {opt}
          </option>
        </select>
      <% true -> %>
        <input
          id={"fs-condition-value-#{@index}"}
          name={"condition[rows][#{@index}][value]"}
          value={@row["value"]}
          type={condition_input_type(@target)}
          phx-debounce="300"
          class="field-input w-full"
        />
    <% end %>
    """
  end

  # The picker the visitor gets, so the rule's value has the stored shape.
  defp condition_input_type(%{field_type: :date}), do: "date"
  defp condition_input_type(%{field_type: :time}), do: "time"
  defp condition_input_type(%{field_type: :datetime}), do: "datetime-local"
  defp condition_input_type(_target), do: "text"

  defp op_label("eq"), do: gettext("is")
  defp op_label("neq"), do: gettext("is not")
  defp op_label("empty"), do: gettext("is empty")
  defp op_label("not_empty"), do: gettext("is not empty")
  defp op_label("contains"), do: gettext("contains")
  defp op_label("not_contains"), do: gettext("doesn't contain")
  defp op_label("gt"), do: gettext("is greater than")
  defp op_label("lt"), do: gettext("is less than")

  # --- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:forms}
    >
      <%!-- Warns before leaving with unsaved settings text (#3590). --%>
      <div
        id="form-builder"
        class="space-y-4"
        phx-hook="UnsavedGuard"
        data-dirty={to_string(unsaved_keys(@form_draft, @form) != [])}
        data-drafts={to_string(unsaved_keys(@form_draft, @form) != [])}
        data-unsaved-message={gettext("You have unsaved changes. Leave without saving?")}
        data-unsaved-action={gettext("Leave without saving")}
        data-unsaved-dismiss={gettext("Keep editing")}
      >
        <div class="flex flex-wrap items-center justify-between gap-3">
          <div class="min-w-0">
            <.link navigate={~p"/editor/forms"} class="text-sm text-base-content/70 hover:underline">
              &larr; {gettext("All forms")}
            </.link>
            <h1 class="mt-1 flex items-center gap-2 text-2xl font-semibold">
              <span class="truncate">{@form.name}</span>
              <span :if={!@form.active} class="rounded bg-base-200 px-1.5 py-0.5 text-xs font-normal">
                {gettext("Inactive")}
              </span>
            </h1>
            <%!-- The form's public page (#2138). An active form answers
                  there, and so does an inactive one with a closed message,
                  which shows the message (#2264, #3813); any other inactive
                  form says so instead of showing an address that 404s. --%>
            <a
              :if={Availability.answers_publicly?(@form)}
              id="form-public-url"
              href={public_url(@form, @current_org)}
              target="_blank"
              rel="noopener"
              class="break-all font-mono text-xs text-base-content/70 hover:underline"
            >
              {public_url(@form, @current_org)}
              <span class="sr-only">{gettext("(opens in a new tab)")}</span>
            </a>
            <p
              :if={!@form.active && Availability.answers_publicly?(@form)}
              id="form-public-closed"
              class="text-xs text-base-content/70"
            >
              {gettext("Inactive: its page shows your message while closed.")}
            </p>
            <p
              :if={!Availability.answers_publicly?(@form)}
              id="form-public-url"
              class="text-xs text-base-content/70"
            >
              {gettext("Not public while inactive.")}
            </p>
          </div>
          <a
            :if={@form.active}
            href={public_url(@form, @current_org)}
            target="_blank"
            rel="noopener"
            class="btn btn-sm btn-default"
          >
            {gettext("Preview")}
          </a>
        </div>

        <div
          id="form-builder-tabs"
          class="tabs flex-wrap"
          role="tablist"
          aria-label={gettext("Form sections")}
          phx-hook="TabKeys"
        >
          <button
            :for={tab <- [:fields, :general, :notifications, :confirmations, :embed, :entries]}
            id={"form-builder-tab-#{tab}"}
            type="button"
            role="tab"
            class="tab"
            aria-selected={to_string(@tab == tab)}
            aria-controls={@tab == tab && "form-builder-panel"}
            tabindex={if @tab == tab, do: "0", else: "-1"}
            phx-click="set_tab"
            phx-value-tab={tab}
          >
            {tab_label(tab)}
            <%!-- Unsaved text on this tab (#3590). --%>
            <span
              :if={unsaved_tab?(@form_draft, @form, tab)}
              id={"form-builder-tab-#{tab}-unsaved"}
              class="ml-1.5 inline-block size-1.5 rounded-full bg-primary align-middle"
            >
              <span class="sr-only">{gettext("Unsaved changes")}</span>
            </span>
          </button>
        </div>

        <div
          id="form-builder-panel"
          role="tabpanel"
          aria-labelledby={"form-builder-tab-#{@tab}"}
          tabindex="0"
          class="focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-primary rounded"
        >
          <div :if={@tab == :fields} class="grid gap-4 lg:grid-cols-[13rem_minmax(0,1fr)_19rem]">
            <%!-- Palette: click a type to append it to the form. --%>
            <aside class="card card-pad h-fit space-y-1" aria-label={gettext("Add a field")}>
              <h2 class="text-xs font-semibold uppercase tracking-wide text-base-content/70">
                {gettext("Add a field")}
              </h2>
              <button
                :for={entry <- palette()}
                type="button"
                phx-click="add_field"
                phx-value-type={entry.type}
                class="flex w-full items-center gap-2 rounded px-2 py-1.5 text-left text-sm hover:bg-base-200"
              >
                <.icon name={entry.icon} class="size-4 text-base-content/60" />
                {entry.label}
              </button>
              <%!-- Not a field type: it splits the form into steps (#2266). --%>
              <div class="border-t border-base-content/10 pt-2 mt-2">
                <button
                  id="add-page-break"
                  type="button"
                  phx-click="add_page_break"
                  class="flex w-full items-center gap-2 rounded px-2 py-1.5 text-left text-sm hover:bg-base-200"
                >
                  <.icon name="hero-scissors" class="size-4 text-base-content/70" />
                  {gettext("Add page break")}
                </button>
                <p class="px-2 text-xs text-base-content/70">
                  {gettext("Splits the form into steps, answered one at a time.")}
                </p>
              </div>
            </aside>

            <%!-- Canvas: the real public-form markup, one selectable card per field. --%>
            <section class="card card-pad" aria-label={gettext("Form preview")}>
              <p :if={@form.description} class="mb-3 text-sm text-base-content/70">
                {@form.description}
              </p>

              <p
                :if={@fields == []}
                class="rounded border border-dashed border-base-300 p-6 text-center text-sm text-base-content/70"
              >
                {gettext("No fields yet — add one from the palette.")}
              </p>

              <div
                id={"builder-canvas-#{@canvas_rev}"}
                phx-hook="Sortable"
                class="grid grid-cols-1 gap-3 sm:grid-cols-6"
              >
                <div
                  :for={field <- @fields}
                  data-sort-id={field.id}
                  class={[
                    field_width_class(field),
                    "group relative rounded-lg border p-3",
                    @selected_id == field.id && "border-primary ring-1 ring-primary",
                    @selected_id != field.id && "border-base-300 hover:border-primary/40"
                  ]}
                >
                  <button
                    type="button"
                    phx-click="select_field"
                    phx-value-id={field.id}
                    aria-label={
                      if Logic.page_break?(field),
                        do: gettext("Edit page break %{label}", label: field.label),
                        else: gettext("Edit field %{label}", label: field.label)
                    }
                    class="absolute inset-0 z-[5] cursor-pointer rounded-lg"
                  ></button>

                  <div class={[
                    "absolute -top-2.5 right-2 z-10 gap-0.5 rounded border border-base-300 bg-base-100 px-0.5 shadow-sm",
                    @selected_id == field.id && "flex",
                    @selected_id != field.id && "hidden group-hover:flex"
                  ]}>
                    <button
                      type="button"
                      data-drag-handle
                      aria-label={
                        if Logic.page_break?(field),
                          do: gettext("Reorder page break %{label}", label: field.label),
                          else: gettext("Reorder field %{label}", label: field.label)
                      }
                      class="cursor-grab active:cursor-grabbing p-1 text-base-content/70 hover:text-base-content"
                    >
                      <.icon name="hero-arrows-up-down" class="size-3.5" />
                    </button>
                    <button
                      :if={!Logic.page_break?(field)}
                      type="button"
                      phx-click="duplicate_field"
                      phx-value-id={field.id}
                      aria-label={gettext("Duplicate field %{label}", label: field.label)}
                      class="p-1 text-base-content/70 hover:text-base-content"
                    >
                      <.icon name="hero-square-2-stack" class="size-3.5" />
                    </button>
                    <button
                      type="button"
                      phx-click="delete_field"
                      phx-value-id={field.id}
                      data-confirm={
                        if Logic.page_break?(field),
                          do: gettext("Delete this page break? Its fields join the step before."),
                          else: gettext("Delete this field?")
                      }
                      data-confirm-action={gettext("Delete")}
                      data-confirm-danger
                      aria-label={
                        if Logic.page_break?(field),
                          do: gettext("Delete page break %{label}", label: field.label),
                          else: gettext("Delete field %{label}", label: field.label)
                      }
                      class="p-1 text-base-content/70 hover:text-error"
                    >
                      <.icon name="hero-trash" class="size-3.5" />
                    </button>
                  </div>

                  <%!-- A page break (#2266) draws as a divider: the step it
                       starts, its title and description. --%>
                  <div
                    :if={Logic.page_break?(field)}
                    id={"canvas-page-break-#{field.id}"}
                    class="flex flex-col gap-1"
                  >
                    <div class="flex items-center gap-2" aria-hidden="true">
                      <span class="h-px flex-1 border-t border-dashed border-base-content/30"></span>
                      <.badge variant="outline" class="inline-flex items-center gap-1">
                        <.icon name="hero-scissors" class="size-3" />
                        {gettext("Page break")}
                      </.badge>
                      <span class="h-px flex-1 border-t border-dashed border-base-content/30"></span>
                    </div>
                    <p class="text-sm font-semibold">
                      <span class="sr-only">{gettext("Page break:")}</span>
                      {field.label}
                    </p>
                    <p :if={field.help_text} class="text-xs text-base-content/70">
                      {field.help_text}
                    </p>
                  </div>
                  <fieldset
                    :if={!Logic.page_break?(field)}
                    disabled
                    class="pointer-events-none select-none"
                  >
                    <.public_form_field field={field} now={DateLimits.local_now(@form)} />
                  </fieldset>
                  <%!-- A hidden input draws nothing, so the card would be blank. --%>
                  <p :if={field.field_type == :hidden} class="text-sm text-base-content/70">
                    <.icon name="hero-eye-slash" class="size-4 align-text-bottom" />
                    {gettext("Hidden field — %{label}", label: field.label)}
                  </p>
                  <%!-- The key entries are stored under — so a rename shows here. --%>
                  <p
                    :if={!Logic.page_break?(field)}
                    id={"canvas-field-name-#{field.id}"}
                    class="mt-1 font-mono text-xs text-base-content/70"
                  >
                    {field.name}
                  </p>
                  <%!-- A reserved name (#2267, #2716): kept working, but flagged. --%>
                  <p
                    :if={KilnCMS.Forms.reserved_field_name?(field.name)}
                    id={"canvas-field-reserved-#{field.id}"}
                    class="mt-1 flex items-center gap-1 text-xs font-medium text-warning-ink"
                  >
                    <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0" />
                    {gettext("Reserved name")}
                  </p>
                  <.condition_badge field={field} fields={@fields} />
                  <%!-- A file field the site can't take files for (#2263). --%>
                  <p
                    :if={field.field_type == :file and @uploads_off}
                    id={"canvas-field-uploads-off-#{field.id}"}
                    class="mt-1 flex items-start gap-1 text-xs font-medium text-warning-ink"
                  >
                    <.icon name="hero-exclamation-triangle" class="mt-px size-3.5 shrink-0" />
                    <span>{uploads_off_text(@uploads_off)} {uploads_off_effect()}</span>
                  </p>
                </div>
              </div>

              <%!-- Nothing else says a drop is a save (#3275). --%>
              <p
                :if={length(@fields) > 1}
                id="canvas-drag-hint"
                class="mt-2 text-xs text-base-content/70"
              >
                {gettext("Drag a field by its arrows to reorder; the order saves as you drop.")}
              </p>

              <div :if={@fields != []} class="mt-4">
                <button
                  type="button"
                  disabled
                  class="rounded bg-primary px-4 py-2 text-sm font-medium text-primary-content opacity-70"
                >
                  {@form.submit_label || gettext("Submit")}
                </button>
              </div>
            </section>

            <%!-- Options panel: edit the selected field in place. --%>
            <aside class="card card-pad h-fit" aria-label={gettext("Field settings")}>
              <% selected = Enum.find(@fields, &(&1.id == @selected_id)) %>
              <p :if={!selected} class="text-sm text-base-content/70">
                {gettext("Select a field on the canvas to edit it, or add one from the palette.")}
              </p>

              <div :if={selected} class="space-y-3">
                <div class="flex items-center justify-between gap-2">
                  <h2 class="text-xs font-semibold uppercase tracking-wide text-base-content/70">
                    {gettext("Field settings")}
                  </h2>
                  <button
                    type="button"
                    phx-click="deselect_field"
                    aria-label={gettext("Close field settings")}
                    class="text-base-content/70 hover:text-base-content"
                  >
                    <.icon name="hero-x-mark" class="size-4" />
                  </button>
                </div>

                <%!-- A page break (#2266) has a title and a description only. --%>
                <form
                  :if={Logic.page_break?(selected)}
                  id={"field-settings-#{selected.id}"}
                  phx-change="update_field"
                  data-writes-at-once
                  phx-submit="update_field"
                  phx-auto-recover="ignore"
                  class="space-y-3 text-sm"
                >
                  <input type="hidden" name="field[id]" value={selected.id} />
                  <p class="text-xs text-base-content/70">
                    {gettext(
                      "The fields after this page break, up to the next one, are one step of the form. Visitors answer one step at a time, and submit at the end."
                    )}
                  </p>
                  <div>
                    <label for="fs-label" class="font-medium">{gettext("Step title")}</label>
                    <input
                      id="fs-label"
                      name="field[label]"
                      value={shown(@field_draft, "label", selected.label)}
                      phx-debounce="300"
                      aria-invalid={invalid(@field_errors, "label")}
                      aria-describedby={described_by(@field_errors, "label")}
                      class="field-input mt-1"
                    />
                    <.setting_errors key="label" errors={@field_errors} />
                  </div>
                  <div>
                    <label for="fs-help" class="font-medium">{gettext("Step description")}</label>
                    <input
                      id="fs-help"
                      name="field[help_text]"
                      value={shown(@field_draft, "help_text", selected.help_text)}
                      phx-debounce="300"
                      aria-invalid={invalid(@field_errors, "help_text")}
                      aria-describedby={described_by(@field_errors, "help_text")}
                      class="field-input mt-1"
                    />
                    <.setting_errors key="help_text" errors={@field_errors} />
                  </div>
                  <div class="flex items-center gap-3 border-t border-base-content/10 pt-3">
                    <button type="submit" class="btn btn-primary btn-sm">{gettext("Save")}</button>
                    <p
                      id="field-settings-status"
                      role="status"
                      aria-live="polite"
                      class="min-w-0 text-xs text-base-content/70"
                    >
                      <span :if={@field_status} class="text-success-ink">{@field_status}</span>
                    </p>
                  </div>
                </form>

                <form
                  :if={!Logic.page_break?(selected)}
                  id={"field-settings-#{selected.id}"}
                  phx-change="update_field"
                  data-writes-at-once
                  phx-submit="update_field"
                  phx-auto-recover="ignore"
                  class="space-y-3 text-sm"
                >
                  <input type="hidden" name="field[id]" value={selected.id} />

                  <div>
                    <label for="fs-label" class="font-medium">{gettext("Label")}</label>
                    <input
                      id="fs-label"
                      name="field[label]"
                      value={shown(@field_draft, "label", selected.label)}
                      phx-debounce="300"
                      aria-invalid={invalid(@field_errors, "label")}
                      aria-describedby={described_by(@field_errors, "label")}
                      class="field-input mt-1"
                    />
                    <.setting_errors key="label" errors={@field_errors} />
                  </div>

                  <div>
                    <label for="fs-name" class="font-medium">{gettext("Machine name")}</label>
                    <input
                      id="fs-name"
                      name="field[name]"
                      value={shown(@field_draft, "name", selected.name)}
                      phx-debounce="blur"
                      aria-invalid={invalid(@field_errors, "name")}
                      aria-describedby={
                        described_by(@field_errors, "name", [
                          KilnCMS.Forms.reserved_field_name?(selected.name) && "fs-name-reserved",
                          "fs-name-hint"
                        ])
                      }
                      class="field-input mt-1 font-mono text-xs"
                    />
                    <.setting_errors key="name" errors={@field_errors} />
                    <p
                      :if={KilnCMS.Forms.reserved_field_name?(selected.name)}
                      id="fs-name-reserved"
                      role="note"
                      class="mt-1 flex items-start gap-1 text-xs text-warning-ink"
                    >
                      <.icon name="hero-exclamation-triangle" class="mt-px size-4 shrink-0" />
                      {reserved_name_note(selected.name)}
                    </p>
                    <p id="fs-name-hint" class="mt-1 text-xs text-base-content/70">
                      {gettext(
                        "Keys this field's value in submissions. Entries already received keep the old key: the Entries tab and CSV export show it as a renamed field; API clients and webhooks use the new name from now on. The autoresponder's [field:…] tokens follow the rename."
                      )}
                      <a
                        id="fs-name-docs"
                        href={docs_url("forms.md#edit-and-rename-form-fields")}
                        target="_blank"
                        rel="noopener"
                        class="link inline-flex items-center gap-1 text-primary-ink"
                      >
                        {gettext("How renaming works")}
                        <.icon name="hero-arrow-top-right-on-square" class="size-3" />
                      </a>
                    </p>
                  </div>

                  <div class="grid grid-cols-2 gap-2">
                    <div>
                      <label for="fs-type" class="font-medium">{gettext("Type")}</label>
                      <select
                        id="fs-type"
                        name="field[field_type]"
                        aria-invalid={invalid(@field_errors, "field_type")}
                        aria-describedby={described_by(@field_errors, "field_type")}
                        class="field-select mt-1"
                      >
                        <option
                          :for={entry <- type_choices(selected.field_type)}
                          value={entry.type}
                          selected={
                            to_string(entry.type) ==
                              to_string(shown(@field_draft, "field_type", selected.field_type))
                          }
                        >
                          {entry.label}
                        </option>
                      </select>
                      <.setting_errors key="field_type" errors={@field_errors} />
                    </div>
                    <div>
                      <label for="fs-width" class="font-medium">{gettext("Width")}</label>
                      <select id="fs-width" name="field[width]" class="field-select mt-1">
                        <option value="full" selected={selected.width == :full}>
                          {gettext("Full")}
                        </option>
                        <option value="half" selected={selected.width == :half}>
                          {gettext("Half")}
                        </option>
                        <option value="third" selected={selected.width == :third}>
                          {gettext("Third")}
                        </option>
                      </select>
                    </div>
                  </div>

                  <label class="flex items-center gap-2">
                    <input type="hidden" name="field[required]" value="false" />
                    <input
                      type="checkbox"
                      name="field[required]"
                      value="true"
                      checked={selected.required}
                      class="size-4 rounded border border-base-content/30 accent-primary"
                    />
                    {gettext("Required")}
                  </label>

                  <.file_field_notes :if={selected.field_type == :file} uploads_off={@uploads_off} />

                  <div :if={selected.field_type in [:select, :radio, :checkboxes]}>
                    <label for="fs-options" class="font-medium">
                      {gettext("Options — one per line")}
                    </label>
                    <textarea
                      id="fs-options"
                      name="field[options]"
                      phx-debounce="300"
                      rows="4"
                      aria-invalid={invalid(@field_errors, "options")}
                      aria-describedby={described_by(@field_errors, "options")}
                      class="field-input mt-1 text-xs"
                    >{shown(@field_draft, "options", Enum.join(selected.options, "\n"))}</textarea>
                    <.setting_errors key="options" errors={@field_errors} />
                  </div>

                  <div :if={selected.field_type == :number} class="grid grid-cols-3 gap-2">
                    <div>
                      <label for="fs-min" class="font-medium">{gettext("Min")}</label>
                      <input
                        id="fs-min"
                        type="number"
                        step="any"
                        name="field[min_value]"
                        value={selected.min_value}
                        phx-debounce="300"
                        class="field-input mt-1"
                      />
                    </div>
                    <div>
                      <label for="fs-max" class="font-medium">{gettext("Max")}</label>
                      <input
                        id="fs-max"
                        type="number"
                        step="any"
                        name="field[max_value]"
                        value={selected.max_value}
                        phx-debounce="300"
                        class="field-input mt-1"
                      />
                    </div>
                    <div>
                      <label for="fs-step" class="font-medium">{gettext("Step")}</label>
                      <input
                        id="fs-step"
                        type="number"
                        step="any"
                        min="0"
                        name="field[step]"
                        value={selected.step}
                        phx-debounce="300"
                        class="field-input mt-1"
                      />
                    </div>
                  </div>

                  <div :if={selected.field_type == :rating}>
                    <label for="fs-stars" class="font-medium">{gettext("Stars")}</label>
                    <input
                      id="fs-stars"
                      type="number"
                      min="1"
                      max="10"
                      step="1"
                      name="field[max_value]"
                      value={selected.max_value && trunc(selected.max_value)}
                      placeholder="5"
                      phx-debounce="300"
                      class="field-input mt-1"
                    />
                  </div>

                  <fieldset
                    :if={DateLimits.attributes(selected.field_type) != []}
                    id="fs-limits"
                    class="min-w-0 space-y-3 border-0 p-0"
                  >
                    <legend class="mb-1 font-medium">{gettext("Limits")}</legend>
                    <%!-- Saved on leaving an input, never while typing: a date
                          input's value is already a valid date (year 0002) at
                          the first digit of its year, and the form is live. --%>

                    <div :if={:no_past in DateLimits.attributes(selected.field_type)}>
                      <label class="flex items-center gap-2">
                        <input type="hidden" name="field[no_past]" value="false" />
                        <input
                          id="fs-no_past"
                          type="checkbox"
                          name="field[no_past]"
                          value="true"
                          checked={selected.no_past}
                          aria-invalid={invalid(@field_errors, "no_past")}
                          aria-describedby={described_by(@field_errors, "no_past", "fs-no_past-hint")}
                          class="size-4 rounded border border-base-content/30 accent-primary"
                        />
                        {gettext("No past dates")}
                      </label>
                      <.setting_errors key="no_past" errors={@field_errors} />
                      <p id="fs-no_past-hint" class="mt-1 text-xs text-base-content/70">
                        {gettext(
                          "Uses the time in %{zone}. Change it in the General tab.",
                          zone: DateLimits.time_zone(@form)
                        )}
                      </p>
                    </div>

                    <div
                      :if={:earliest_date in DateLimits.attributes(selected.field_type)}
                      class="grid grid-cols-2 gap-2"
                    >
                      <div>
                        <label for="fs-earliest_date" class="font-medium">{gettext("Earliest date")}</label>
                        <input
                          id="fs-earliest_date"
                          type="date"
                          name="field[earliest_date]"
                          value={shown(@field_draft, "earliest_date", selected.earliest_date)}
                          phx-debounce="blur"
                          aria-invalid={invalid(@field_errors, "earliest_date")}
                          aria-describedby={described_by(@field_errors, "earliest_date")}
                          class="field-input mt-1"
                        />
                        <.setting_errors key="earliest_date" errors={@field_errors} />
                      </div>
                      <div>
                        <label for="fs-latest_date" class="font-medium">{gettext("Latest date")}</label>
                        <input
                          id="fs-latest_date"
                          type="date"
                          name="field[latest_date]"
                          value={shown(@field_draft, "latest_date", selected.latest_date)}
                          phx-debounce="blur"
                          aria-invalid={invalid(@field_errors, "latest_date")}
                          aria-describedby={described_by(@field_errors, "latest_date")}
                          class="field-input mt-1"
                        />
                        <.setting_errors key="latest_date" errors={@field_errors} />
                      </div>
                    </div>

                    <div
                      :if={:earliest_time in DateLimits.attributes(selected.field_type)}
                      class="grid grid-cols-2 gap-2"
                    >
                      <div>
                        <label for="fs-earliest_time" class="font-medium">{gettext("Earliest time")}</label>
                        <input
                          id="fs-earliest_time"
                          type="time"
                          name="field[earliest_time]"
                          value={
                            shown(
                              @field_draft,
                              "earliest_time",
                              selected.earliest_time && DateLimits.text(selected.earliest_time)
                            )
                          }
                          phx-debounce="blur"
                          aria-invalid={invalid(@field_errors, "earliest_time")}
                          aria-describedby={described_by(@field_errors, "earliest_time")}
                          class="field-input mt-1"
                        />
                        <.setting_errors key="earliest_time" errors={@field_errors} />
                      </div>
                      <div>
                        <label for="fs-latest_time" class="font-medium">{gettext("Latest time")}</label>
                        <input
                          id="fs-latest_time"
                          type="time"
                          name="field[latest_time]"
                          value={
                            shown(
                              @field_draft,
                              "latest_time",
                              selected.latest_time && DateLimits.text(selected.latest_time)
                            )
                          }
                          phx-debounce="blur"
                          aria-invalid={invalid(@field_errors, "latest_time")}
                          aria-describedby={described_by(@field_errors, "latest_time")}
                          class="field-input mt-1"
                        />
                        <.setting_errors key="latest_time" errors={@field_errors} />
                      </div>
                    </div>

                    <div :if={:slot_minutes in DateLimits.attributes(selected.field_type)}>
                      <label for="fs-slot_minutes" class="font-medium">
                        {gettext("Slot length (minutes)")}
                      </label>
                      <input
                        id="fs-slot_minutes"
                        type="number"
                        min="1"
                        step="1"
                        name="field[slot_minutes]"
                        value={shown(@field_draft, "slot_minutes", selected.slot_minutes)}
                        placeholder="30"
                        phx-debounce="blur"
                        aria-invalid={invalid(@field_errors, "slot_minutes")}
                        aria-describedby={
                          described_by(@field_errors, "slot_minutes", "fs-slot_minutes-hint")
                        }
                        class="field-input mt-1"
                      />
                      <.setting_errors key="slot_minutes" errors={@field_errors} />
                      <p id="fs-slot_minutes-hint" class="mt-1 text-xs text-base-content/70">
                        {gettext(
                          "Counted from the earliest time, or from midnight, each day. Must divide evenly into 24 hours."
                        )}
                      </p>
                    </div>
                  </fieldset>

                  <div :if={!no_placeholder?(selected.field_type)}>
                    <label for="fs-placeholder" class="font-medium">{gettext("Placeholder")}</label>
                    <input
                      id="fs-placeholder"
                      name="field[placeholder]"
                      value={shown(@field_draft, "placeholder", selected.placeholder)}
                      phx-debounce="300"
                      aria-invalid={invalid(@field_errors, "placeholder")}
                      aria-describedby={described_by(@field_errors, "placeholder")}
                      class="field-input mt-1"
                    />
                    <.setting_errors key="placeholder" errors={@field_errors} />
                  </div>

                  <div :if={selected.field_type != :file}>
                    <label for="fs-default" class="font-medium">{gettext("Default value")}</label>
                    <input
                      id="fs-default"
                      name="field[default_value]"
                      value={shown(@field_draft, "default_value", selected.default_value)}
                      phx-debounce="300"
                      aria-invalid={invalid(@field_errors, "default_value")}
                      aria-describedby={
                        described_by(@field_errors, "default_value", [
                          unmatched_default_note(selected) && "fs-default-unmatched",
                          default_value_hint(selected.field_type) && "fs-default-hint"
                        ])
                      }
                      class="field-input mt-1"
                    />
                    <.setting_errors key="default_value" errors={@field_errors} />
                    <%!-- A stored default that pre-selects nothing (#2718): kept, but flagged. --%>
                    <p
                      :if={unmatched_default_note(selected)}
                      id="fs-default-unmatched"
                      role="note"
                      class="mt-1 flex items-start gap-1 text-xs text-warning-ink"
                    >
                      <.icon name="hero-exclamation-triangle" class="mt-px size-4 shrink-0" />
                      {unmatched_default_note(selected)}
                    </p>
                    <p
                      :if={default_value_hint(selected.field_type)}
                      id="fs-default-hint"
                      class="mt-1 text-xs text-base-content/70"
                    >
                      {default_value_hint(selected.field_type)}
                    </p>
                  </div>

                  <div>
                    <label for="fs-help" class="font-medium">{gettext("Help text")}</label>
                    <input
                      id="fs-help"
                      name="field[help_text]"
                      value={shown(@field_draft, "help_text", selected.help_text)}
                      phx-debounce="300"
                      aria-invalid={invalid(@field_errors, "help_text")}
                      aria-describedby={described_by(@field_errors, "help_text")}
                      class="field-input mt-1"
                    />
                    <.setting_errors key="help_text" errors={@field_errors} />
                  </div>

                  <div class="flex items-center gap-3 border-t border-base-content/10 pt-3">
                    <button type="submit" class="btn btn-primary btn-sm">{gettext("Save")}</button>
                    <%!-- Always present, so assistive tech hears each new status
                         rather than a node that appeared and was missed. --%>
                    <p
                      id="field-settings-status"
                      role="status"
                      aria-live="polite"
                      class="min-w-0 text-xs text-base-content/70"
                    >
                      <span :if={@field_status} class="text-success-ink">{@field_status}</span>
                      <span :for={notice <- @field_notices} class="block">{notice}</span>
                    </p>
                  </div>
                  <%!-- The opt-in rewrite of the rename just reported (#2344). --%>
                  <div :if={@pending_key_rename} id="rename-entry-keys" class="space-y-1">
                    <button
                      type="button"
                      phx-click="rename_entry_keys"
                      data-confirm={
                        ngettext(
                          "Move the value of the %{count} entry holding “%{old}” to “%{new}”, unless it already has one under “%{new}”? That includes a value left by a deleted field of that name. Webhooks already sent and exports already downloaded keep “%{old}”, and the builder cannot undo this.",
                          "Move the values of up to %{count} entries holding “%{old}” to “%{new}”? Entries that already have a value under “%{new}” are left as they are. That includes values left by a deleted field of that name. Webhooks already sent and exports already downloaded keep “%{old}”, and the builder cannot undo this.",
                          @pending_key_rename.count,
                          old: @pending_key_rename.from,
                          new: @pending_key_rename.to
                        )
                      }
                      data-confirm-action={gettext("Move values")}
                      class="btn btn-ghost btn-sm"
                    >
                      <.icon name="hero-arrow-path" class="size-4" />
                      {ngettext(
                        "Rename the key in this entry too",
                        "Rename the key in these %{count} entries too",
                        @pending_key_rename.count
                      )}
                    </button>
                  </div>
                </form>

                <.condition_settings
                  :if={Logic.conditionable?(selected.field_type)}
                  field={selected}
                  targets={condition_targets(selected, @fields)}
                  state={@condition_state}
                  errors={@field_errors}
                  status={@condition_status}
                />
              </div>
            </aside>
          </div>

          <section :if={@tab == :general} class="card card-pad max-w-2xl">
            <%!-- Every settings tab's inputs render `@form_draft` over what is
                  stored, and its `phx-change` keeps that draft (#3552). --%>
            <form
              id="form-general"
              phx-change="draft_form"
              phx-submit="save_form"
              class="grid gap-3 sm:grid-cols-2"
            >
              <div>
                <label for="gf-name" class="text-sm font-medium">{gettext("Name")}</label>
                <input
                  id="gf-name"
                  name="form[name]"
                  value={shown(@form_draft, "name", @form.name)}
                  phx-debounce="300"
                  required
                  class="field-input mt-1"
                />
              </div>
              <div>
                <label for="gf-slug" class="text-sm font-medium">{gettext("Slug")}</label>
                <input
                  id="gf-slug"
                  name="form[slug]"
                  value={shown(@form_draft, "slug", @form.slug)}
                  phx-debounce="300"
                  required
                  aria-describedby="gf-slug-hint"
                  class="field-input mt-1"
                />
                <%!-- No redirect follows a slug change (#2339). --%>
                <p id="gf-slug-hint" class="mt-1 text-xs text-base-content/70">
                  {gettext(
                    "Changing the slug changes the form's public address, its embed code and its API path. Links and embeds that use the old slug stop working: Kiln does not redirect them."
                  )}
                </p>
              </div>
              <div class="sm:col-span-2">
                <label for="gf-description" class="text-sm font-medium">{gettext("Description")}</label>
                <textarea
                  id="gf-description"
                  name="form[description]"
                  rows="2"
                  phx-debounce="300"
                  class="field-input mt-1"
                >{shown(@form_draft, "description", @form.description)}</textarea>
              </div>
              <div>
                <label for="gf-submit-label" class="text-sm font-medium">
                  {gettext("Submit button label")}
                </label>
                <input
                  id="gf-submit-label"
                  name="form[submit_label]"
                  value={shown(@form_draft, "submit_label", @form.submit_label)}
                  placeholder={gettext("Submit")}
                  phx-debounce="300"
                  class="field-input mt-1"
                />
              </div>
              <label class="flex items-center gap-2 self-end text-sm">
                <input type="hidden" name="form[active]" value="false" />
                <input
                  type="checkbox"
                  name="form[active]"
                  value="true"
                  checked={shown(@form_draft, "active", to_string(@form.active)) == "true"}
                  class="size-4 rounded border border-base-content/30 accent-primary"
                />
                {gettext("Active (accepting submissions)")}
              </label>
              <div class="sm:col-span-2">
                <label for="gf-time-zone" class="text-sm font-medium">{gettext("Time zone")}</label>
                <input
                  id="gf-time-zone"
                  name="form[time_zone]"
                  value={shown(@form_draft, "time_zone", @form.time_zone)}
                  list="gf-time-zones"
                  phx-debounce="300"
                  placeholder={KilnCMS.Events.default_time_zone()}
                  autocomplete="off"
                  aria-describedby="gf-time-zone-help"
                  class="field-input mt-1"
                />
                <datalist id="gf-time-zones">
                  <option
                    :for={zone <- BackupComponents.time_zone_suggestions(@form.time_zone)}
                    value={zone}
                  />
                </datalist>
                <p id="gf-time-zone-help" class="mt-1 text-xs text-base-content/70">
                  {gettext(
                    "Decides when a date has passed, for fields set to “No past dates”. Submitted dates and times are never converted. Leave blank for this deployment's time zone, %{zone}.",
                    zone: KilnCMS.Events.default_time_zone()
                  )}
                </p>
              </div>
              <%!-- Human verification (#2249). While no form can ask for it the
                    box is disabled and not submitted at all, so a save of this
                    tab leaves the setting as it is — unless it is on, when it
                    stays editable so the admin can still switch it off (the
                    validation only refuses switching it on). --%>
              <div class="sm:col-span-2 space-y-1">
                <label class="flex items-center gap-2 text-sm">
                  <input
                    :if={@challenge_available or @form.challenge == :always}
                    type="hidden"
                    name="form[challenge]"
                    value="off"
                  />
                  <input
                    id="gf-challenge"
                    type="checkbox"
                    name="form[challenge]"
                    value="always"
                    checked={shown(@form_draft, "challenge", to_string(@form.challenge)) == "always"}
                    disabled={!@challenge_available and @form.challenge != :always}
                    aria-describedby="gf-challenge-help"
                    class="size-4 rounded border border-base-content/30 accent-primary"
                  />
                  {gettext("Ask visitors to complete a human-verification check")}
                </label>
                <p
                  :if={!@challenge_available}
                  id="gf-challenge-help"
                  class="text-xs text-base-content/70"
                >
                  {challenge_unavailable_text(@challenge_status)}
                  <.link
                    :if={@challenge_status != :not_allowed}
                    id="gf-challenge-settings"
                    navigate={~p"/editor/human-verification"}
                    class="link font-medium text-primary-ink"
                  >
                    {gettext("Human verification settings")}
                  </.link>
                  <.learn_more
                    id="gf-challenge-docs"
                    doc="human-verification.md"
                    section="public-forms"
                  />
                </p>
                <p
                  :if={@challenge_available}
                  id="gf-challenge-help"
                  class="text-xs text-base-content/70"
                >
                  {gettext(
                    "Submissions without a completed check are kept in Spam for review instead of being sent on. Headless sites must send the check's token as _kiln_challenge, and their hostnames must be listed by the operator, or everything they send lands in Spam. Submissions from pages loaded before you switch this on also land in Spam."
                  )}
                  <span :if={@challenge_interactive} id="gf-challenge-interactive">
                    {gettext(
                      "Visitors will tick a checkbox before sending. Without it, submissions are held in Spam for review."
                    )}
                  </span>
                  <.learn_more
                    id="gf-challenge-docs"
                    doc="human-verification.md"
                    section="public-forms"
                  />
                </p>
              </div>
              <%!-- Availability (#2264): a schedule, entry limits and what a
                    visitor reads while the form is closed. --%>
              <fieldset
                id="gf-availability"
                class="sm:col-span-2 grid gap-3 border-t border-base-300 pt-4 sm:grid-cols-2"
              >
                <legend class="sr-only">{gettext("Availability")}</legend>
                <div class="sm:col-span-2 flex flex-wrap items-center justify-between gap-2">
                  <h3 class="text-sm font-semibold">{gettext("Availability")}</h3>
                  <span
                    id="gf-availability-status"
                    class={[
                      "rounded px-2 py-0.5 text-xs",
                      availability_badge_class(Availability.status(@form))
                    ]}
                  >
                    {availability_label(Availability.status(@form))}
                  </span>
                </div>
                <div>
                  <label for="gf-opens-at" class="text-sm font-medium">{gettext("Opens")}</label>
                  <input
                    id="gf-opens-at"
                    type="datetime-local"
                    name="form[opens_at]"
                    value={shown(@form_draft, "opens_at", stored_value(@form, "opens_at"))}
                    aria-describedby="gf-schedule-help"
                    class="field-input mt-1"
                  />
                </div>
                <div>
                  <label for="gf-closes-at" class="text-sm font-medium">{gettext("Closes")}</label>
                  <input
                    id="gf-closes-at"
                    type="datetime-local"
                    name="form[closes_at]"
                    value={shown(@form_draft, "closes_at", stored_value(@form, "closes_at"))}
                    aria-describedby="gf-schedule-help"
                    class="field-input mt-1"
                  />
                </div>
                <% new_zone = schedule_zone_change(@form_draft, @form) %>
                <p
                  :if={new_zone}
                  id="gf-schedule-zone-change"
                  role="status"
                  class="sm:col-span-2 -mt-1 flex items-start gap-1.5 rounded border border-warning/40 bg-warning/10 p-2 text-xs"
                >
                  <.icon name="hero-clock" class="mt-px size-3.5 shrink-0 text-warning-ink" />
                  <span>
                    {gettext(
                      "When you save, Opens and Closes are read in %{zone}, the new time zone. They keep the times shown, so the form opens and closes at a different moment. Change them if it shouldn't.",
                      zone: new_zone
                    )}
                  </span>
                </p>
                <p id="gf-schedule-help" class="sm:col-span-2 -mt-1 text-xs text-base-content/70">
                  {gettext(
                    "Times are in %{zone}, the form's time zone. Leave either blank for no limit on that side. Pages can take a few minutes to show the change; submissions are refused on time.",
                    zone: DateLimits.time_zone(@form)
                  )}
                  <.learn_more
                    id="gf-availability-docs"
                    section="open-and-close-a-form-on-a-schedule"
                  />
                </p>
                <div>
                  <label for="gf-max-entries" class="text-sm font-medium">
                    {gettext("Maximum entries")}
                  </label>
                  <input
                    id="gf-max-entries"
                    type="number"
                    min="1"
                    max="1000000"
                    step="1"
                    name="form[max_entries]"
                    value={shown(@form_draft, "max_entries", @form.max_entries)}
                    phx-debounce="300"
                    placeholder={gettext("No limit")}
                    aria-describedby="gf-max-entries-help"
                    class="field-input mt-1"
                  />
                  <p id="gf-max-entries-help" class="mt-1 text-xs text-base-content/70">
                    {gettext(
                      "Counts the entries stored now, spam left out. Deleting entries makes room again."
                    )}
                  </p>
                </div>
                <div>
                  <label for="gf-max-per-email" class="text-sm font-medium">
                    {gettext("Maximum entries per email address")}
                  </label>
                  <input
                    id="gf-max-per-email"
                    type="number"
                    min="1"
                    max="1000"
                    step="1"
                    name="form[max_entries_per_email]"
                    value={shown(@form_draft, "max_entries_per_email", @form.max_entries_per_email)}
                    phx-debounce="300"
                    placeholder={gettext("No limit")}
                    aria-describedby="gf-max-per-email-help"
                    class="field-input mt-1"
                  />
                  <p id="gf-max-per-email-help" class="mt-1 text-xs text-base-content/70">
                    {if Enum.any?(@fields, &(&1.field_type == :email)),
                      do:
                        gettext(
                          "Counted by the first email field a visitor fills in. A visitor over the limit is told that address has already been used, so anyone who types an address learns whether it has sent this form."
                        ),
                      else:
                        gettext(
                          "This form has no email field, so this limit has nothing to count until you add one."
                        )}
                  </p>
                </div>
                <div class="sm:col-span-2">
                  <label for="gf-closed-message" class="text-sm font-medium">
                    {gettext("Message while closed")}
                  </label>
                  <textarea
                    id="gf-closed-message"
                    name="form[closed_message]"
                    rows="2"
                    phx-debounce="300"
                    placeholder={gettext("This form is no longer accepting submissions.")}
                    aria-describedby="gf-closed-message-help"
                    class="field-input mt-1"
                  >{shown(@form_draft, "closed_message", @form.closed_message)}</textarea>
                  <p id="gf-closed-message-help" class="mt-1 text-xs text-base-content/70">
                    {gettext(
                      "Shown in place of the fields before the form opens, after it closes and once it is full. With a message, an inactive form shows it too, instead of a page that isn't found."
                    )}
                  </p>
                </div>
                <div class="sm:col-span-2">
                  <label for="gf-retention" class="text-sm font-medium">
                    {gettext("Keep entries")}
                  </label>
                  <select
                    id="gf-retention"
                    name="form[retention_days]"
                    aria-describedby="gf-retention-help"
                    class="field-select mt-1"
                  >
                    {Phoenix.HTML.Form.options_for_select(
                      FormRetentionOptions.form_options(@form.retention_days, @site_retention),
                      to_string(shown(@form_draft, "retention_days", @form.retention_days))
                    )}
                  </select>
                  <p id="gf-retention-help" class="mt-1 text-xs text-base-content/70">
                    {gettext(
                      "Entries are deleted this long after they arrive, spam included, by a job that runs once a day. The site default is set in Form settings."
                    )}
                    <span :if={!@retention_job_on} id="gf-retention-job-off">
                      {retention_job_off_text()}
                    </span>
                    <.learn_more id="gf-retention-docs" section="delete-old-entries-automatically" />
                  </p>
                </div>
              </fieldset>
              <div class="sm:col-span-2 space-y-2">
                <.draft_conflict conflicts={@draft_conflicts} tab={:general} />
                <.button type="submit" variant="primary">{gettext("Save")}</.button>
              </div>
            </form>
          </section>

          <section :if={@tab == :notifications} class="card card-pad max-w-2xl">
            <form
              id="form-notifications"
              phx-change="draft_form"
              phx-submit="save_form"
              class="space-y-3"
            >
              <div>
                <label for="nf-email" class="text-sm font-medium">{gettext("Notify email")}</label>
                <input
                  id="nf-email"
                  name="form[notify_email]"
                  value={shown(@form_draft, "notify_email", @form.notify_email)}
                  phx-debounce="300"
                  placeholder="team@example.com"
                  class="field-input mt-1"
                />
                <p class="mt-1 text-xs text-base-content/70">
                  {gettext("Each submission is mailed here. Leave blank for no notification.")}
                </p>
              </div>
              <%!-- With the answers, or only a link to them (#3826). --%>
              <div>
                <label for="nf-contents" class="text-sm font-medium">
                  {gettext("What the email contains")}
                </label>
                <select
                  id="nf-contents"
                  name="form[notify_contents]"
                  aria-describedby="nf-contents-help"
                  class="field-input mt-1"
                >
                  {Phoenix.HTML.Form.options_for_select(
                    notify_contents_options(),
                    shown(@form_draft, "notify_contents", stored_value(@form, "notify_contents"))
                  )}
                </select>
                <div id="nf-contents-help" class="mt-1 space-y-1 text-xs text-base-content/70">
                  <p>
                    {gettext(
                      "Email passes through servers Kiln doesn't control. If this form collects health or other sensitive data, send only a link. That email names your site, not the form, and only an administrator of this site can open the entries."
                    )}
                    <.learn_more
                      id="nf-contents-docs"
                      section="choose-what-the-notification-contains"
                    />
                  </p>
                  <p
                    :if={
                      omits_answers?(
                        shown(
                          @form_draft,
                          "notify_contents",
                          stored_value(@form, "notify_contents")
                        )
                      ) and mails_answers_to_submitter?(@form, @fields)
                    }
                    id="nf-contents-autoresponder"
                  >
                    {gettext(
                      "This form's confirmation email still sends the visitor the answers its text names with [field:…]. Change that on the Confirmations tab."
                    )}
                  </p>
                </div>
              </div>
              <.draft_conflict conflicts={@draft_conflicts} tab={:notifications} />
              <.button type="submit" variant="primary">{gettext("Save")}</.button>
            </form>
          </section>

          <section :if={@tab == :confirmations} class="card card-pad max-w-2xl">
            <form
              id="form-confirmations"
              phx-change="draft_form"
              phx-submit="save_form"
              class="space-y-3"
            >
              <div>
                <label for="cf-success" class="text-sm font-medium">{gettext("Success message")}</label>
                <input
                  id="cf-success"
                  name="form[success_message]"
                  value={shown(@form_draft, "success_message", @form.success_message)}
                  phx-debounce="300"
                  class="field-input mt-1"
                />
                <p class="mt-1 text-xs text-base-content/70">
                  {gettext("Shown on the thank-you page after a successful submission.")}
                </p>
              </div>

              <%!-- Where the visitor goes next (#2264). Here, beside the message
                    it follows, and in no other tab: a tab saves only what it
                    shows. Text, not `type="url"`, because a path is allowed. --%>
              <div>
                <label for="cf-redirect" class="text-sm font-medium">
                  {gettext("Redirect after submission (optional)")}
                </label>
                <input
                  id="cf-redirect"
                  type="text"
                  inputmode="url"
                  autocomplete="off"
                  spellcheck="false"
                  name="form[redirect_url]"
                  value={shown(@form_draft, "redirect_url", @form.redirect_url)}
                  phx-debounce="300"
                  placeholder="/thanks"
                  aria-invalid={@redirect_error && "true"}
                  aria-describedby={redirect_described_by(@redirect_error)}
                  class="field-input mt-1 font-mono text-xs"
                />
                <p
                  :if={@redirect_error}
                  id="cf-redirect-error"
                  class="mt-1 flex items-start gap-1 text-xs text-error"
                >
                  <.icon name="hero-exclamation-circle" class="mt-px size-4 shrink-0" />{@redirect_error}
                </p>
                <p
                  :if={@redirect_status == :unused}
                  id="cf-redirect-unused"
                  class="mt-1 flex items-start gap-1 text-xs text-warning-ink"
                >
                  <.icon name="hero-exclamation-triangle" class="mt-px size-4 shrink-0" />
                  {gettext(
                    "The saved redirect isn't being used, so visitors see the success message. Check that its site is this site's main address or is listed in Form settings, or enter a different redirect."
                  )}
                </p>
                <p
                  :if={@redirect_status == :away}
                  id="cf-redirect-away"
                  class="mt-1 flex items-start gap-1 text-xs text-warning-ink"
                >
                  <.icon name="hero-arrow-top-right-on-square" class="mt-px size-4 shrink-0" />
                  {gettext(
                    "This redirect leaves this site. The other site decides what visitors see there, and can send them somewhere else."
                  )}
                </p>
                <div id="cf-redirect-help" class="mt-1 space-y-1 text-xs text-base-content/70">
                  <p>
                    {gettext(
                      "A path on this site, like /thanks, or a full https:// address on this site or one listed in Form settings. Leave blank to show only the success message."
                    )}
                    <.link navigate={~p"/editor/forms/settings"} class="underline">
                      {gettext("Form settings")}
                    </.link>
                  </p>
                  <p>
                    {gettext(
                      "A path is used exactly as you write it. Without a language at the start, published pages open in the site's default language. Some other pages, such as membership, use the visitor's saved language."
                    )}
                  </p>
                  <p>
                    {gettext(
                      "A path opens on the address the visitor is using. To always open this site's main address, enter it in full, starting with %{url}. If this site has other addresses, list them in Form settings to use them in full.",
                      url: KilnCMSWeb.Tenant.base_url(@current_org)
                    )}
                  </p>
                  <p>
                    {gettext(
                      "Don't use a path, or a full address on this site, that redirects to a different host or port. Some browsers block that after the entry is saved, and the visitor may send the form again. Enter the final address in full instead, and list its site in Form settings unless it's this site's main address."
                    )}
                  </p>
                  <p>
                    {gettext(
                      "An embedded form shows the success message and a link instead. If the address can't be used, for example because its site was removed from the list or this site's address changed, visitors see the success message."
                    )}
                  </p>
                </div>
              </div>

              <hr class="border-t border-base-content/10" />

              <label class="flex items-center gap-2 text-sm">
                <input type="hidden" name="form[autoresponder_enabled]" value="false" />
                <input
                  type="checkbox"
                  name="form[autoresponder_enabled]"
                  value="true"
                  checked={
                    shown(
                      @form_draft,
                      "autoresponder_enabled",
                      to_string(@form.autoresponder_enabled)
                    ) == "true"
                  }
                  class="size-4 rounded border border-base-content/30 accent-primary"
                />
                {gettext("Email the submitter a confirmation")}
              </label>
              <p class="text-xs text-base-content/70">
                {gettext("Only sends when the form has an email field and the visitor filled it in.")}
              </p>

              <div>
                <label for="cf-ar-subject" class="text-sm font-medium">{gettext("Subject")}</label>
                <input
                  id="cf-ar-subject"
                  name="form[autoresponder_subject]"
                  value={shown(@form_draft, "autoresponder_subject", @form.autoresponder_subject)}
                  placeholder={gettext("Thanks for contacting us: [form-name]")}
                  phx-debounce="300"
                  class="field-input mt-1"
                />
              </div>
              <div>
                <label for="cf-ar-body" class="text-sm font-medium">{gettext("Body")}</label>
                <textarea
                  id="cf-ar-body"
                  name="form[autoresponder_body]"
                  rows="4"
                  phx-debounce="300"
                  class="field-input mt-1"
                >{shown(@form_draft, "autoresponder_body", @form.autoresponder_body)}</textarea>
              </div>
              <p
                :if={withheld = withheld_token_list(@form, @fields)}
                id="cf-ar-withheld"
                role="note"
                class="flex items-start gap-1 text-xs text-warning-ink"
              >
                <.icon name="hero-exclamation-triangle" class="mt-px size-4 shrink-0" />
                <span>
                  {gettext(
                    "The saved subject or body uses %{tokens}. Kiln now leaves that empty in the email. Remove it and save.",
                    tokens: withheld
                  )}
                </span>
              </p>
              <p id="cf-ar-tokens" class="text-xs text-base-content/70">
                {gettext("Available tokens: %{tokens}",
                  tokens: autoresponder_token_hint(@form, @fields)
                )}
              </p>
              <p id="cf-ar-tokens-why" class="text-xs text-base-content/70">
                {gettext(
                  "Text a visitor typed is never repeated in this email, because anyone could use the form to send their own message to someone else's address."
                )}
              </p>
              <p
                :if={Enum.any?(@fields, &(&1.field_type == :email))}
                id="cf-ar-email-token"
                class="text-xs text-base-content/70"
              >
                {gettext(
                  "An email address is left out when the part before the @ has a + or another symbol, except dots, hyphens and underscores. The email is still sent."
                )}
              </p>
              <%!-- What the Fields tab does to these tokens (#2561, #2343). --%>
              <p id="cf-ar-token-hint" class="text-xs text-base-content/70">
                {gettext(
                  "Renaming a field updates its token here; a field used here can't be deleted while confirmations are on."
                )}
              </p>
              <p :if={Logic.conditional?(@fields)} class="text-xs text-base-content/70">
                {gettext(
                  "A field its condition hid leaves its token blank. The confirmation goes to the first email field that was shown and filled in."
                )}
              </p>

              <.draft_conflict conflicts={@draft_conflicts} tab={:confirmations} />
              <.button type="submit" variant="primary">{gettext("Save")}</.button>
            </form>
          </section>

          <section :if={@tab == :embed} class="card card-pad max-w-2xl space-y-2">
            <label class="text-sm font-medium">{gettext("Embed on another site")}</label>

            <%!-- The saved form, not the draft: an unsaved closed message is
                 not what the embed shows yet. --%>
            <p
              :if={!Availability.answers_publicly?(@form)}
              id="form-embed-not-found"
              class="text-xs text-warning"
            >
              {gettext(
                "This form is inactive — the embed shows “Form not found” until you activate it."
              )}
            </p>
            <p
              :if={!@form.active && Availability.answers_publicly?(@form)}
              id="form-embed-closed-message"
              class="text-xs text-base-content/70"
            >
              {gettext("This form is inactive — the embed shows your message while closed.")}
            </p>

            <p :if={is_nil(@embed_origins_label)} class="text-xs text-warning">
              {gettext(
                "Cross-site embedding is off: this form may only be framed by pages on its own site. List the sites that should be allowed to embed it below."
              )}
            </p>

            <p :if={@embed_origins_label} class="text-xs text-base-content/70">
              {gettext("Sites allowed to embed this form: %{origins}",
                origins: @embed_origins_label
              )}
            </p>

            <div class="flex items-center gap-2">
              <input
                type="text"
                value={embed_snippet(@form.slug, @current_org)}
                readonly
                aria-label={gettext("Embed code")}
                class="field-input min-w-0 flex-1 font-mono text-xs"
              />
              <button
                type="button"
                id="copy-embed-code"
                phx-hook="Clipboard"
                data-clipboard-text={embed_snippet(@form.slug, @current_org)}
                class="btn btn-sm btn-default shrink-0"
              >
                {gettext("Copy")}
              </button>
            </div>

            <p class="text-xs text-base-content/70">
              {gettext("The iframe sizes itself to the form.")}
            </p>

            <hr class="border-t border-base-content/10" />

            <form id="form-embed" phx-change="draft_form" phx-submit="save_form" class="space-y-3">
              <fieldset class="space-y-1">
                <legend class="text-sm font-medium">{gettext("Who may embed this form")}</legend>
                <p class="text-xs text-base-content/70">
                  {gettext(
                    "This setting applies to this form only — another site's forms are unaffected by what you allow here."
                  )}
                </p>
                <%!-- #1133: the operator's ceiling. Says that one exists, never
                   what is in it — the list would enumerate other sites'
                   partners on a shared deployment (#1130). --%>
                <p :if={KilnCMS.Forms.EmbedCeiling.locked?()} class="text-xs text-base-content/70">
                  {gettext(
                    "The operator of this deployment has capped which sites may embed forms. You can narrow that list here but not add to it — ask them to allow a site that is refused."
                  )}
                </p>

                <label class="flex items-center gap-2 text-sm">
                  <input
                    type="radio"
                    name="form[embed_mode]"
                    value="inherit"
                    checked={shown(@form_draft, "embed_mode", embed_mode(@form)) == "inherit"}
                    class="size-4 accent-primary"
                  />
                  {gettext("Use this site's default")}
                </label>

                <label class="flex items-center gap-2 text-sm">
                  <input
                    type="radio"
                    name="form[embed_mode]"
                    value="closed"
                    checked={shown(@form_draft, "embed_mode", embed_mode(@form)) == "closed"}
                    class="size-4 accent-primary"
                  />
                  {gettext("This site only")}
                </label>

                <label class="flex items-center gap-2 text-sm">
                  <input
                    type="radio"
                    name="form[embed_mode]"
                    value="list"
                    checked={shown(@form_draft, "embed_mode", embed_mode(@form)) == "list"}
                    class="size-4 accent-primary"
                  />
                  {gettext("Only these sites:")}
                </label>
              </fieldset>

              <input
                id="cf-embed-origins"
                name="form[embed_origins]"
                value={shown(@form_draft, "embed_origins", embed_origins_value(@form))}
                phx-debounce="300"
                aria-label={gettext("Sites allowed to embed this form")}
                placeholder="https://example.com, https://blog.example.com"
                class="field-input font-mono text-xs"
              />
              <p class="text-xs text-base-content/70">
                {gettext(
                  "Comma-separated origins (scheme and host, optionally a port). Pages on this form's own site may always frame it."
                )}
              </p>

              <.draft_conflict conflicts={@draft_conflicts} tab={:embed} />
              <.button type="submit" variant="primary">{gettext("Save")}</.button>
            </form>
          </section>

          <section :if={@tab == :entries} class="max-w-3xl space-y-3">
            <% retention = form_retention(@form, @site_retention) %>
            <p
              :if={retention != :error}
              id="entries-retention"
              class="flex items-center gap-1.5 text-sm text-base-content/80"
            >
              <.icon name="hero-clock" class="size-4 shrink-0" />
              <span :if={elem(retention, 1) && @retention_job_on}>
                {ngettext(
                  "Entries are deleted %{count} day after they arrive.",
                  "Entries are deleted %{count} days after they arrive.",
                  elem(retention, 1)
                )}
              </span>
              <span :if={elem(retention, 1) && !@retention_job_on}>
                {retention_job_off_text()}
              </span>
              <span :if={is_nil(elem(retention, 1))}>
                {gettext("Entries are kept until you delete them.")}
              </span>
            </p>
            <p
              :if={@form.max_entries && @accepted_count}
              id="entries-limit"
              class="flex items-center gap-1.5 text-sm text-base-content/80"
            >
              <.icon name="hero-inbox-stack" class="size-4 shrink-0" />
              <span>
                {ngettext(
                  "%{count} of %{max} entry stored.",
                  "%{count} of %{max} entries stored.",
                  @accepted_count,
                  max: @form.max_entries
                )}
                <span :if={@accepted_count >= @form.max_entries} class="font-medium">
                  {gettext("The form is full and refuses new entries.")}
                </span>
              </span>
            </p>
            <%!-- A full form keeps drawing its fields until a submission is
                  refused (#3843): offer to stop it. --%>
            <div
              :if={
                @form.active && @form.max_entries && @accepted_count &&
                  @accepted_count >= @form.max_entries
              }
              id="entries-full"
              class="flex flex-wrap items-center gap-2 rounded border border-base-300 bg-base-200/60 p-3 text-sm"
            >
              <p class="min-w-0 flex-1">
                {gettext(
                  "Visitors still see the form's fields and only learn it is full when they send it. Deactivate it to stop that."
                )}
              </p>
              <button
                id="entries-deactivate"
                type="button"
                phx-click="deactivate_full_form"
                phx-disable-with={gettext("Deactivating…")}
                class="btn btn-default px-2 py-1 text-xs"
              >
                <.icon name="hero-pause-circle" class="size-3.5" />
                {gettext("Deactivate this form")}
              </button>
            </div>
            <%!-- #2505: only a site admin can fix this, and Spam is deleted. --%>
            <div
              :if={@challenge_broken and @form.challenge == :always}
              id="entries-challenge-broken"
              role="alert"
              class="flex items-start gap-2 rounded border border-error/40 bg-error/10 p-3 text-sm"
            >
              <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0 text-error-ink" />
              <p>
                {gettext(
                  "This site's human-verification settings can't be used, so every entry to this form is held in Spam, even when the visitor completed the check. Held entries are deleted with the rest of Spam, so review them before then."
                )}
                <.link
                  id="entries-challenge-settings"
                  navigate={~p"/editor/human-verification"}
                  class="link font-medium text-primary-ink"
                >
                  {gettext("Human verification settings")}
                </.link>
              </p>
            </div>
            <div
              :if={@held_wrong_host > 0}
              id="entries-held-wrong-host"
              role="status"
              class="flex items-start gap-2 rounded border border-warning/40 bg-warning/10 p-3 text-sm"
            >
              <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0 text-warning-ink" />
              <p>
                <%= if @held_wrong_host > held_count_cap() do %>
                  {gettext(
                    "More than 1,000 entries in Spam were held because their human-verification check was completed on a hostname this form doesn't accept. If a headless site sends this form, ask the operator to add its hostname to CHALLENGE_HOSTNAMES. Held entries are deleted with the rest of Spam, so review them before then."
                  )}
                <% else %>
                  {ngettext(
                    "%{count} entry in Spam was held because its human-verification check was completed on a hostname this form doesn't accept. If a headless site sends this form, ask the operator to add its hostname to CHALLENGE_HOSTNAMES. Held entries are deleted with the rest of Spam, so review them before then.",
                    "%{count} entries in Spam were held because their human-verification check was completed on a hostname this form doesn't accept. If a headless site sends this form, ask the operator to add its hostname to CHALLENGE_HOSTNAMES. Held entries are deleted with the rest of Spam, so review them before then.",
                    @held_wrong_host
                  )}
                <% end %>
                <.learn_more
                  id="entries-held-docs"
                  doc="human-verification.md"
                  section="review-held-submissions"
                />
              </p>
            </div>
            <div class="flex flex-wrap items-center justify-between gap-2">
              <div class="flex flex-wrap items-center gap-3">
                <div role="group" aria-label={gettext("Filter by status")} class="flex gap-1">
                  <button
                    :for={{value, label} <- status_filters()}
                    type="button"
                    phx-click="filter_status"
                    phx-value-status={value}
                    aria-pressed={to_string(@status_filter == parse_status(value))}
                    class={[
                      "rounded border px-2 py-1 text-xs",
                      if(@status_filter == parse_status(value),
                        do: "border-primary bg-primary text-primary-content",
                        else: "border-base-content/20 hover:bg-base-200"
                      )
                    ]}
                  >
                    {label}
                  </button>
                </div>
                <%!-- Held entries wait in Spam (#2249); how to review them (#2503). --%>
                <span :if={@form.challenge == :always} class="text-xs">
                  <.learn_more
                    id="entries-spam-docs"
                    doc="human-verification.md"
                    section="review-held-submissions"
                  />
                </span>
              </div>

              <a
                href={
                  ~p"/editor/forms/#{@form.id}/entries/export.csv?#{export_query(@status_filter)}"
                }
                class="btn btn-default px-2 py-1 text-xs"
              >
                <.icon name="hero-arrow-down-tray" class="size-3.5" />{gettext("Export CSV")}
              </a>
            </div>

            <%!-- The mail jobs re-read the entry when they run and skip a spam or
                 deleted one (#2992); "Mark as reviewed" cancels nothing (#3027). --%>
            <p
              :if={@submissions != [] and (@form.notify_email || @form.autoresponder_enabled)}
              id="entries-mail-hint"
              role="note"
              class="flex items-start gap-1.5 text-xs text-base-content/70"
            >
              <.icon name="hero-envelope" class="mt-px size-3.5 shrink-0" />
              <span>
                {gettext(
                  "Marking an entry spam, or deleting it, before its notification or confirmation email is sent cancels that email."
                )}
              </span>
            </p>

            <div
              :if={MapSet.size(@selected_submissions) > 0}
              class="flex items-center gap-2 rounded border border-base-content/15 bg-base-200/50 p-2 text-xs"
            >
              <span>
                {ngettext(
                  "%{count} selected",
                  "%{count} selected",
                  MapSet.size(@selected_submissions),
                  count: MapSet.size(@selected_submissions)
                )}
              </span>
              <button
                type="button"
                phx-click="bulk_mark_spam"
                class="btn btn-default px-2 py-0.5 text-xs"
              >
                {gettext("Mark as spam")}
              </button>
              <button
                type="button"
                phx-click="bulk_mark_reviewed"
                class="btn btn-default px-2 py-0.5 text-xs"
              >
                {gettext("Mark as reviewed")}
              </button>
              <button
                type="button"
                phx-click="clear_selection"
                class="btn-link text-base-content/70 underline hover:text-base-content"
              >
                {gettext("Clear")}
              </button>
            </div>

            <p
              :if={@entries_pending}
              id="form-submissions-loading"
              role="status"
              class="text-sm text-base-content/70"
            >
              {gettext("Loading entries…")}
            </p>

            <.empty_state
              :if={@submissions == [] and not @entries_pending}
              id="form-submissions-empty"
              icon="hero-inbox-arrow-down"
              title={gettext("No submissions yet")}
              compact
            >
              {gettext("Entries appear here as soon as someone submits this form.")}
            </.empty_state>

            <button
              :if={@submissions != []}
              type="button"
              phx-click="select_all_visible"
              class="btn-link text-xs text-base-content/70 underline hover:text-base-content"
            >
              {gettext("Select all visible")}
            </button>

            <ul :if={@submissions != []} class="space-y-2">
              <li
                :for={submission <- @submissions}
                class="card rounded border border-base-content/10 p-3 text-sm"
              >
                <div class="flex items-center justify-between gap-2">
                  <div class="flex items-center gap-2">
                    <input
                      :if={markable?(submission)}
                      type="checkbox"
                      phx-click="toggle_select"
                      phx-value-id={submission.id}
                      checked={MapSet.member?(@selected_submissions, submission.id)}
                      aria-label={gettext("Select this submission")}
                      class="size-4 rounded border-base-content/30 accent-primary"
                    />
                    <span class={[
                      "inline-flex items-center rounded-full px-2 py-0.5 text-xs font-medium",
                      status_badge_class(submission.status)
                    ]}>
                      {status_label(submission.status)}
                    </span>
                    <span :if={submission.spam_score > 0} class="text-xs text-base-content/70">
                      {gettext("score %{score}", score: submission.spam_score)}
                    </span>
                    <span
                      :if={submission.challenge}
                      class="inline-flex items-center rounded-full bg-base-content/10 px-2 py-0.5 text-xs font-medium text-base-content/70"
                      title={challenge_title(submission.challenge)}
                    >
                      {challenge_label(submission.challenge)}
                    </span>
                  </div>
                  <time
                    id={"submission-#{submission.id}"}
                    phx-hook="LocalTime"
                    datetime={DateTime.to_iso8601(submission.inserted_at)}
                    class="text-xs text-base-content/70"
                  >
                    {Calendar.strftime(submission.inserted_at, "%Y-%m-%d %H:%M")} UTC
                  </time>
                </div>
                <p
                  :if={
                    @retention_job_on && retention != :error &&
                      deleted_on(submission.inserted_at, elem(retention, 1))
                  }
                  id={"submission-#{submission.id}-deletes"}
                  class="mt-1 text-xs text-base-content/70"
                >
                  {gettext("Deleted on %{date}",
                    date: deleted_on(submission.inserted_at, elem(retention, 1))
                  )}
                </p>
                <% {current, orphaned} = entry_rows(submission.data, Logic.input_fields(@fields)) %>
                <dl class="mt-1 grid gap-x-4 gap-y-0.5 sm:grid-cols-2">
                  <div :for={{field, value} <- current} class="flex gap-2">
                    <dt class="font-medium">
                      {field.label}
                      <span class="font-mono text-xs font-normal text-base-content/70">
                        {field.name}
                      </span>
                    </dt>
                    <dd class="min-w-0 break-words text-base-content/80">
                      <.entry_value
                        value={value}
                        file={entry_file(@entry_files, submission, field.name)}
                      />
                    </dd>
                  </div>
                </dl>
                <div
                  :if={orphaned != []}
                  id={"submission-#{submission.id}-orphaned"}
                  class="mt-2 rounded border border-dashed border-base-content/20 p-2"
                >
                  <p class="text-xs font-medium text-base-content/70">
                    {gettext("From a renamed or removed field")}
                  </p>
                  <dl class="mt-1 grid gap-x-4 gap-y-0.5 sm:grid-cols-2">
                    <div :for={{key, value} <- orphaned} class="flex gap-2">
                      <dt class="font-mono text-xs">{key}</dt>
                      <dd class="min-w-0 break-words text-base-content/80">
                        <.entry_value
                          value={value}
                          file={entry_file(@entry_files, submission, key)}
                        />
                      </dd>
                    </div>
                  </dl>
                </div>
                <% unlisted = unlisted_files(@entry_files, submission) %>
                <div
                  :if={unlisted != []}
                  id={"submission-#{submission.id}-files"}
                  class="mt-2 rounded border border-dashed border-base-content/20 p-2"
                >
                  <p class="text-xs font-medium text-base-content/70">
                    {gettext("Files sent under a field name this entry no longer has")}
                  </p>
                  <dl class="mt-1 grid gap-x-4 gap-y-0.5 sm:grid-cols-2">
                    <div :for={{key, file} <- unlisted} class="flex gap-2">
                      <dt class="font-mono text-xs">{key}</dt>
                      <dd class="min-w-0 break-words text-base-content/80">
                        <.entry_value value={file.filename} file={file} />
                      </dd>
                    </div>
                  </dl>
                </div>
                <div class="mt-2 flex items-center gap-2 text-xs">
                  <button
                    :if={submission.status in [:new, :reviewed]}
                    type="button"
                    phx-click="mark_submission_spam"
                    phx-value-id={submission.id}
                    class="btn btn-default px-2 py-0.5 text-xs"
                  >
                    {gettext("Mark as spam")}
                  </button>
                  <button
                    :if={submission.status in [:new, :spam]}
                    type="button"
                    phx-click="mark_submission_reviewed"
                    phx-value-id={submission.id}
                    class="btn btn-default px-2 py-0.5 text-xs"
                  >
                    {gettext("Mark as reviewed")}
                  </button>
                  <button
                    type="button"
                    phx-click="delete_submission"
                    phx-value-id={submission.id}
                    data-confirm={gettext("Delete this submission?")}
                    data-confirm-action={gettext("Delete submission")}
                    data-confirm-danger
                    aria-label={gettext("Delete submission")}
                    class="ml-auto rounded p-1 hover:bg-base-200 hover:text-error"
                  >
                    <.icon name="hero-trash" class="size-3.5" />
                  </button>
                </div>
              </li>
            </ul>
          </section>
        </div>
      </div>
    </Layouts.console>
    """
  end
end
