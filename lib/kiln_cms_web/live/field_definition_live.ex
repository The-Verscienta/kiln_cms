defmodule KilnCMSWeb.FieldDefinitionLive do
  @moduledoc """
  Custom fields (`/editor/fields`) — the admin-UI-first half of the schema. An
  admin defines typed custom fields per content type (the Directus "add a field
  in the UI" workflow, within decision D4); the content editor then renders an
  input per definition and `Changes.ApplyCustomFields` coerces/validates the
  values into each record's `custom_fields` map. Admin-only, mirroring the
  `FieldDefinition` policy.

  Fields attach to either a **built-in** (compiled) content type or an
  admin-defined **dynamic** one (`/editor/types` — decision D17). Each type
  checkbox encodes a scope: a compiled type's atom name, or `"def:<uuid>"` for
  a dynamic type, unpacked into `content_type` XOR `type_definition_id` by
  `normalize/2`.

  A definition still has exactly one owner, so ticking several types creates one
  definition per type under the same machine name. Each is then its own row —
  edited, renamed or deleted without touching the others — while delivery sees
  the same `custom_fields` key on every type that carries it.

  The machine name follows the label as it is typed until the admin edits the
  name themselves, and a name already defined on a ticked type is refused before
  anything is written — for every ticked type, not only the first.

  A reference field carries its **link fields** (R3) under it, as "Details on
  each connection": the quantity of each ingredient a recipe connects, the
  role of each author. They are added, edited, ordered and deleted in place,
  one small form at a time, and offer only the plain field types
  (`FieldDefinition.link_field_types/0`).

  A `:group` field carries its **sub-fields** the same way, as "Fields in
  each row": the amount and the unit of each dosage. The same small forms add,
  edit, order and delete them, and offer more types
  (`FieldDefinition.row_field_types/0`); the parent
  column differs (`group_of_id` rather than `link_of_id`), because a
  sub-field's value lives inside the group's own value.

  Both forms first ask what a field holds: a value, or a relationship (R9,
  #2025, after Toolset's relationship wizard). A relationship is a
  `:reference` field set up in four steps — which records connect, how many
  on each side, what each side calls it, and the delete rule — and read back
  as one sentence from both sides. The steps only reword the stored options
  (`target_type(s)`, `multiple`, `min_items`/`max_items`, `max_sources`,
  `inverse_label`/`inverse_name`, `on_target_delete`).

  A `:flexible` field (#2282) holds an ordered list of items of different
  kinds, and carries its **item types** under it, as "Item types": a hero, a
  quote, a feature grid. An item type is a `:group` row owned through
  `flex_of_id`; it is added, edited, ordered and deleted in place like a link
  field, and carries its own "Fields in each item" (the same sub-field panel,
  plus a "Setting" flag that files a value under the item's settings rather
  than its content). An item's sub-field may itself be a flexible field, down to
  `FieldDefinition.max_flexible_depth/0` levels, each with its own panel. The
  items are data with settings, not page layout. Deleting an item type, or a
  whole flexible field, first counts the stored items it removes and asks again
  if that number moved (`delete_confirm`).

  **Changing a field's type** converts its stored values (#3881,
  `KilnCMS.CMS.FieldRetype`), which can take minutes on a large site, so such a
  save runs in a task (`retype`) and the page stays up meanwhile, refusing
  further changes. The save names no limits. Refused because values would be
  lost, it shows the numbers of that refusal and asks; confirming sends those
  numbers back, and a count that moved since is refused and asked again. The
  limits are only ever the ones in the socket: `remove_at_most` and
  `rewrite_at_most` from a client are dropped. Any other event drops a pending
  question.

  Leaving the page does not stop the change (`GuardedAsync.start_detached/4`).
  A page opened meanwhile lists the field as it was. A second type change of it
  waits for the first and is refused as changed elsewhere.
  """
  use KilnCMSWeb, :live_view

  # The field types a typed-in default applies to (#1820): the ones
  # `ApplyCustomFields` coerces a default to. A media item or a reference is
  # picked, not typed; a computed field derives its value; and the composite
  # and plugin types take a shape a single box can't give.
  @default_types ~w(string text url integer float boolean date datetime select)

  # The types `multiple_field/1` asks "one or a list" of (a reference asks it
  # in `relationship_counts/1`), the list-capable types by the name a form
  # posts — looked up, never `String.to_atom/1` — and the typed scalar lists
  # (#2289: numbers, dates, links, …), and a `:user` field's people (#2681).
  @holds_types [:media, :group, :user] ++ KilnCMS.CMS.ScalarLists.types()
  @list_type_names Map.new(KilnCMS.CMS.Changes.ClearMultiple.list_types(), &{to_string(&1), &1})
  @typed_list_types KilnCMS.CMS.ScalarLists.typed()

  import KilnCMSWeb.ComputedBuilderComponents, only: [compute_builder: 1]
  import KilnCMSWeb.ConditionsBuilderComponents, only: [conditions_field: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.ClearMultiple
  alias KilnCMS.CMS.Changes.ClearWidget
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.Computed
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.DynamicDefaults
  alias KilnCMS.CMS.Errors.FieldValuesNotSynced
  alias KilnCMS.CMS.Errors.FieldValuesWouldBeLost
  alias KilnCMS.CMS.Errors.SectionLayoutNotKept
  alias KilnCMS.CMS.FieldConstraints
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldSection
  alias KilnCMS.CMS.FieldTypes
  alias KilnCMS.CMS.FieldWidgets
  alias KilnCMS.CMS.FlexiblePath
  alias KilnCMS.CMS.SectionLayouts
  alias KilnCMS.CMS.Validations.FieldCondition
  alias KilnCMS.Types.UnknownAtom
  alias KilnCMSWeb.ComputedBuilder
  alias KilnCMSWeb.ConditionsBuilder
  alias KilnCMSWeb.CustomFieldAliases
  alias KilnCMSWeb.GuardedAsync

  @impl true
  def mount(_params, _session, socket) do
    actor = socket.assigns.current_user
    org = socket.assigns.current_org

    {:ok,
     socket
     |> assign(:actor, actor)
     |> assign(:page_title, gettext("Custom fields"))
     |> assign(:content_types, ContentTypes.all())
     |> assign(:dynamic_types, ContentTypes.dynamic_all(org))
     # The new-field picker offers `:flexible` (#2282); an existing field's edit
     # form does not (a field is never retyped to or from it,
     # `Validations.FlexibleRetype`), and a sub-field's picker is its own list.
     |> assign(:field_types, FieldDefinition.field_types())
     |> assign(:target_types, ContentTypes.options(org))
     |> assign(:edit, nil)
     |> assign(:link_form, nil)
     |> assign(:item_form, nil)
     |> assign(:delete_confirm, nil)
     |> assign(:retype, nil)
     |> assign(:default_scopes, [])
     |> assign(:samples, %{})
     # The builder's static lists, built once: each is a page of gettext
     # calls, and rebuilding them per keystroke is wasted work.
     |> assign(:recipes, Computed.Recipes.all())
     |> assign(:function_categories, KilnCMSWeb.ComputedBuilderComponents.categories())
     |> reset_create_form()
     |> load_definitions()
     |> assign_create_builder()}
  end

  # `?type=<scope>` arrives from the content-types screen right after a type is
  # created (#1817), and from its "Manage fields" link: that type starts ticked,
  # and stays ticked after each field is added. Only a scope this page offers a
  # checkbox for is taken — anything else is ignored rather than trusted.
  @impl true
  def handle_params(params, _uri, %{assigns: %{content_types: _}} = socket) do
    offered = scope_values(socket.assigns)
    default_scopes = params |> Map.get("type") |> List.wrap() |> Enum.filter(&(&1 in offered))

    {:noreply,
     socket
     |> assign(:default_scopes, default_scopes)
     |> assign(:scopes, default_scopes)
     |> assign(:cond_siblings, create_siblings(socket.assigns, default_scopes))
     |> assign(:copy_siblings, copy_siblings(socket.assigns, default_scopes))
     |> assign_create_builder()}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # --- a type change under way (#3881) ----------------------------------------

  # While one runs, a write that meets its locks waits for it and would hold the
  # page up, so nothing is taken but typing in the add form. The open form is
  # inert then; an event from it is a second press or an echo.
  @impl true
  def handle_event(event, _params, %{assigns: %{retype: %{running?: true}}} = socket)
      when event in [
             "save_edit",
             "validate_edit",
             "link_save",
             "link_validate",
             "retype_confirm",
             "retype_cancel"
           ],
      do: {:noreply, socket}

  def handle_event(event, _params, %{assigns: %{retype: %{running?: true}}} = socket)
      when event != "validate" do
    {:noreply,
     put_flash(
       socket,
       :info,
       gettext("A field's type is being changed. Wait until that is done, then try again.")
     )}
  end

  # The numbers go back as the server gave them, from the socket: the event
  # carries nothing.
  def handle_event(
        "retype_confirm",
        _params,
        %{assigns: %{retype: %{lost: lost} = retype}} = socket
      ) do
    limits = %{"remove_at_most" => lost.removed, "rewrite_at_most" => lost.rewritten}
    {:noreply, start_retype(socket, retype, limits)}
  end

  # The question stands only for the form it was asked about: any other event
  # than typing in the add form drops it.
  def handle_event(event, params, %{assigns: %{retype: %{}}} = socket) when event != "validate",
    do: handle_event(event, params, assign(socket, :retype, nil))

  def handle_event(event, _params, socket) when event in ["retype_confirm", "retype_cancel"],
    do: {:noreply, socket}

  # --- create ----------------------------------------------------------------

  def handle_event("validate", %{"field_definition" => params} = event, socket)
      when is_map(params) do
    params = apply_kind(params)
    scopes = selected_scopes(params)
    name_edited? = name_edited?(event["_target"], params, socket.assigns.name_edited?)
    params = if name_edited?, do: params, else: suggest_name(params)
    params = drop_default_on_type_change(params, socket.assigns.form)
    {params, builder} = ComputedBuilder.apply_params(params, socket.assigns.builder)
    {socket, conds} = apply_create_conditions(socket, params, scopes)

    form =
      socket.assigns.form
      |> validate_definition(
        params
        |> normalize(List.first(scopes), nil, socket.assigns.selection_catalog)
        |> put_rules(conds, params["field_type"], socket.assigns.cond_siblings)
      )
      |> refuse_duplicates(params, scopes, socket.assigns)

    {:noreply,
     socket
     |> assign(:form, form)
     |> assign(:scopes, scopes)
     |> assign(:name_edited?, name_edited?)
     |> assign(:scope_error, nil)
     |> assign(:builder, builder)
     |> assign_create_builder()}
  end

  def handle_event("create", %{"field_definition" => params}, socket) when is_map(params) do
    params = apply_kind(params)
    scopes = selected_scopes(params)
    # A submit without a preceding change event (or with the name cleared)
    # still gets the name its label suggests.
    params = if blank?(params["name"]), do: suggest_name(params), else: params
    {params, builder} = ComputedBuilder.apply_params(params, socket.assigns.builder)
    {socket, conds} = apply_create_conditions(socket, params, scopes)
    assigns = socket.assigns
    socket = socket |> assign(:scopes, scopes) |> assign(:builder, builder)

    forms =
      Enum.map(scopes, fn scope ->
        # A new field goes to the end of its type's list (#1818); the list's
        # drag handles and arrows move it from there.
        params =
          params
          |> normalize(scope, nil, assigns.selection_catalog)
          |> put_rules(conds, params["field_type"], assigns.cond_siblings)
          |> Map.put("position", next_position(assigns.definitions, scope))

        assigns.actor
        |> create_form(assigns.current_org)
        |> validate_definition(params)
        |> refuse_duplicates(params, scopes, assigns)
      end)

    cond do
      scopes == [] ->
        {:noreply,
         socket
         |> assign(
           :form,
           validate_definition(
             assigns.form,
             normalize(params, nil, nil, assigns.selection_catalog)
           )
         )
         |> assign(:scope_error, gettext("Pick at least one content type."))}

      invalid = Enum.find(forms, &(not &1.source.valid?)) ->
        # Submitting an invalid form writes nothing; it is what marks every
        # error on it for display.
        {:error, form} = AshPhoenix.Form.submit(invalid, params: nil)
        {:noreply, socket |> assign(:form, form) |> assign_create_builder()}

      true ->
        {:noreply, create_all(socket, forms)}
    end
  end

  # --- inline edit -----------------------------------------------------------

  def handle_event("edit", %{"id" => id}, socket) when is_binary(id) do
    case edit_form(id, socket.assigns.actor, socket.assigns.current_org) do
      {:ok, form} ->
        {:noreply,
         socket
         |> assign(:edit, %{
           id: id,
           form: form,
           builder: ComputedBuilder.new(form[:compute].value),
           ctx: nil,
           conds: edit_conds(socket.assigns, id),
           cond_siblings: edit_siblings(socket.assigns, id),
           copy_siblings: edit_siblings(socket.assigns, id, :copy)
         })
         |> assign_edit_builder()}

      # Gone since the page loaded, or a field of an unknown type (#2605),
      # which no read but the list's returns: nothing to edit.
      :error ->
        {:noreply,
         socket
         |> load_definitions()
         |> put_flash(:error, gettext("That field can't be edited."))}
    end
  end

  def handle_event("cancel_edit", _params, socket), do: {:noreply, assign(socket, :edit, nil)}

  # The form is already closed: the second submit of a double click, or a
  # change event that was on its way when the first one saved.
  def handle_event(event, _params, %{assigns: %{edit: nil}} = socket)
      when event in ["validate_edit", "save_edit"],
      do: {:noreply, socket}

  def handle_event("validate_edit", %{"field_definition" => params}, socket)
      when is_map(params) do
    params = params |> apply_kind() |> drop_default_on_type_change(socket.assigns.edit.form)
    {params, builder} = ComputedBuilder.apply_params(params, socket.assigns.edit.builder)
    old = socket.assigns.edit

    conds = ConditionsBuilder.apply_params(old.conds, params["conditions"], old.cond_siblings)

    edit = %{
      old
      | form:
          validate_definition(
            old.form,
            params
            |> normalize(nil, old.form.source.data, socket.assigns.selection_catalog)
            |> put_rules(conds, params["field_type"], old.cond_siblings)
          ),
        builder: builder,
        conds: conds
    }

    {:noreply, socket |> assign(:edit, edit) |> assign_edit_builder()}
  end

  def handle_event("save_edit", %{"field_definition" => params}, socket) when is_map(params) do
    {params, builder} =
      params |> apply_kind() |> ComputedBuilder.apply_params(socket.assigns.edit.builder)

    old = socket.assigns.edit

    conds = ConditionsBuilder.apply_params(old.conds, params["conditions"], old.cond_siblings)

    # A field renamed out of a section it was the last of takes the
    # section's layout to the new name (#2652): the admin renamed the
    # section, one field at a time. The write decides it from a fresh read in
    # its own transaction (`Changes.KeepSectionLayouts`), not from this page.
    submitted =
      params
      |> normalize(nil, old.form.source.data, socket.assigns.selection_catalog)
      |> put_rules(conds, params["field_type"], old.cond_siblings)
      |> Map.put("carry_section_layout?", "true")
      # A held list (#2680) narrows only here, on the admin's own save, after
      # the form warned that each record keeps its first item
      # (`narrowing_warning({:held, _})`). Every other update keeps it a list.
      |> Map.put("narrow_held_list?", "true")

    {:noreply,
     socket
     |> assign(:edit, %{old | builder: builder, conds: conds})
     |> save_definition(:edit, submitted)}
  end

  def handle_event("delete", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    # Unknown-type rows (#2605) included: deleting one is all this page
    # offers for it.
    socket =
      with {:ok, definition} <-
             CMS.get_field_definition(id,
               actor: actor,
               tenant: org,
               context: FieldDefinition.all_types_context()
             ),
           :ok <- refuse_if_read(definition, org),
           :ok <- CMS.destroy_field_definition(definition, actor: actor, tenant: org) do
        socket
        |> load_definitions()
        |> put_flash(:info, gettext("Field deleted."))
      else
        {:read_by, labels} ->
          put_flash(
            socket,
            :error,
            gettext("%{fields} reads this field in a condition: remove that condition first.",
              fields: labels
            )
          )

        {:error, error} ->
          put_flash(socket, :error, delete_failed_message(error))

        _ ->
          put_flash(socket, :error, gettext("Couldn't delete that field."))
      end

    {:noreply, assign(socket, :edit, nil)}
  end

  # --- conditions (#2277) ----------------------------------------------------

  # "Add a condition", the trash button, "Remove condition": the rows live in
  # the live view (the form posts them on every change), so these only edit
  # that state. Nothing is read or written here, but they are admin-only like
  # the rest of the page, so each re-checks.
  def handle_event("cond_add", %{"ctx" => ctx, "rule" => rule}, socket)
      when ctx in ["create", "edit", "link"] and rule in ["visible_when", "required_when"] do
    {:noreply,
     with_conds(socket, ctx, fn state, siblings ->
       ConditionsBuilder.add(state, rule, siblings)
     end)}
  end

  def handle_event("cond_remove", %{"ctx" => ctx, "rule" => rule, "index" => index}, socket)
      when ctx in ["create", "edit", "link"] and rule in ["visible_when", "required_when"] and
             is_binary(index) do
    case Integer.parse(index) do
      {index, ""} ->
        {:noreply,
         with_conds(socket, ctx, fn state, _siblings ->
           ConditionsBuilder.remove(state, rule, index)
         end)}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("cond_clear", %{"ctx" => ctx, "rule" => rule}, socket)
      when ctx in ["create", "edit", "link"] and rule in ["visible_when", "required_when"] do
    {:noreply,
     with_conds(socket, ctx, fn state, _siblings -> ConditionsBuilder.clear(state, rule) end)}
  end

  # --- link fields (R3) -----------------------------------------------------

  # "Add a detail" under a reference field, or "Add a field" under a group: a
  # small create form scoped to it. Which of the two the parent is decides the
  # column the new row is owned through (`link_params/3`).
  def handle_event("link_new", %{"parent" => parent_id}, socket) when is_binary(parent_id) do
    case link_parent(socket.assigns, parent_id) do
      nil ->
        {:noreply, socket}

      kind ->
        form = link_create_form(socket.assigns.actor, socket.assigns.current_org, parent_id)

        {:noreply,
         assign(socket, :link_form, %{
           parent: parent_id,
           kind: kind,
           id: nil,
           form: form,
           name_edited?: false,
           conds: ConditionsBuilder.new(),
           cond_siblings: link_siblings(socket.assigns, parent_id, nil, kind),
           type_options: sub_field_type_options(socket.assigns, kind, parent_id, nil)
         })}
    end
  end

  def handle_event("link_edit", %{"id" => id}, socket) when is_binary(id) do
    case find_link(socket, id) do
      nil ->
        {:noreply, socket}

      link ->
        form = link_edit_form(link, socket.assigns.actor, socket.assigns.current_org)
        parent = FieldDefinition.parent_id(link)
        kind = link_kind(socket.assigns, link)

        {:noreply,
         assign(socket, :link_form, %{
           parent: parent,
           kind: kind,
           id: id,
           form: form,
           name_edited?: true,
           conds: ConditionsBuilder.new(link),
           cond_siblings: link_siblings(socket.assigns, parent, id, kind),
           type_options: sub_field_type_options(socket.assigns, kind, parent, link)
         })}
    end
  end

  def handle_event("link_cancel", _params, socket),
    do: {:noreply, assign(socket, :link_form, nil)}

  def handle_event(
        "link_validate",
        %{"link_field" => params} = event,
        %{assigns: %{link_form: %{} = lf}} = socket
      )
      when is_map(params) do
    name_edited? =
      lf.id != nil or name_edited?(event["_target"], params, lf.name_edited?, "link_field")

    params = if name_edited?, do: params, else: suggest_name(params)
    params = drop_default_on_type_change(params, lf.form)
    conds = ConditionsBuilder.apply_params(lf.conds, params["conditions"], lf.cond_siblings)

    # Through `validate_definition/2`, as a field's own form: a widget card
    # (#2673) the changed settings no longer offer leaves the page with them.
    form =
      validate_definition(
        lf.form,
        params |> link_params(lf) |> put_link_rules(lf, conds, params["field_type"])
      )

    {:noreply,
     assign(socket, :link_form, %{lf | form: form, name_edited?: name_edited?, conds: conds})}
  end

  def handle_event(
        "link_save",
        %{"link_field" => params},
        %{assigns: %{link_form: %{} = lf}} = socket
      )
      when is_map(params) do
    params = if lf.id == nil and blank?(params["name"]), do: suggest_name(params), else: params

    conds = ConditionsBuilder.apply_params(lf.conds, params["conditions"], lf.cond_siblings)

    submitted =
      params
      |> link_params(lf, socket.assigns)
      |> put_link_rules(lf, conds, params["field_type"])

    {:noreply,
     socket
     |> assign(:link_form, %{lf | conds: conds})
     |> save_definition(:link_form, submitted)}
  end

  # A change or submit from a form no longer open (cancelled in another tab).
  def handle_event(event, _params, socket) when event in ["link_validate", "link_save"],
    do: {:noreply, socket}

  def handle_event("link_move", %{"id" => id, "dir" => dir}, socket)
      when is_binary(id) and dir in ["up", "down"] do
    with %{} = link <- find_link(socket, id),
         parent_id = FieldDefinition.parent_id(link),
         ids = socket.assigns.link_fields |> Map.get(parent_id, []) |> Enum.map(& &1.id),
         index when is_integer(index) <- Enum.find_index(ids, &(&1 == id)),
         target = if(dir == "up", do: index - 1, else: index + 1),
         true <- target >= 0 and target < length(ids) do
      moved = ids |> List.delete_at(index) |> List.insert_at(target, id)
      {:noreply, reorder_links(socket, parent_id, moved)}
    else
      _ -> {:noreply, socket}
    end
  end

  # --- item types of a flexible field (#2282) ---------------------------------

  # "Add an item type" under a flexible field (top-level or an item's own
  # sub-field): a small create form scoped to it. Every event here looks its
  # target up in what this page loaded for this site, so an id from another
  # site, or one that is not an item type or flexible field, does nothing; the
  # writes themselves run as the actor and are refused for anyone but an admin.
  def handle_event("item_type_new", %{"parent" => flex_id}, socket) when is_binary(flex_id) do
    if Map.has_key?(socket.assigns.flexible_index, flex_id) do
      {:noreply,
       socket
       |> assign(:delete_confirm, nil)
       |> assign(:item_form, %{
         parent: flex_id,
         id: nil,
         form: item_create_form(socket.assigns.actor, socket.assigns.current_org, flex_id),
         name_edited?: false
       })}
    else
      {:noreply, socket}
    end
  end

  def handle_event("item_type_edit", %{"id" => id}, socket) when is_binary(id) do
    case Map.get(socket.assigns.item_type_index, id) do
      nil ->
        {:noreply, socket}

      item_type ->
        {:noreply,
         socket
         |> assign(:delete_confirm, nil)
         |> assign(:item_form, %{
           parent: item_type.flex_of_id,
           id: id,
           form: item_edit_form(item_type, socket.assigns.actor, socket.assigns.current_org),
           name_edited?: true
         })}
    end
  end

  def handle_event("item_type_cancel", _params, socket),
    do: {:noreply, assign(socket, :item_form, nil)}

  def handle_event(
        "item_type_validate",
        %{"item_type" => params} = event,
        %{assigns: %{item_form: %{} = itf}} = socket
      )
      when is_map(params) do
    name_edited? =
      itf.id != nil or name_edited?(event["_target"], params, itf.name_edited?, "item_type")

    params = if name_edited?, do: params, else: suggest_name(params)

    form =
      itf.form
      |> AshPhoenix.Form.validate(item_params(params, itf))
      |> refuse_duplicate_item(params, itf, socket.assigns)

    {:noreply, assign(socket, :item_form, %{itf | form: form, name_edited?: name_edited?})}
  end

  def handle_event(
        "item_type_save",
        %{"item_type" => params},
        %{assigns: %{item_form: %{} = itf}} = socket
      )
      when is_map(params) do
    params = if itf.id == nil and blank?(params["name"]), do: suggest_name(params), else: params

    form =
      itf.form
      |> AshPhoenix.Form.validate(item_params(params, itf, socket.assigns))
      |> refuse_duplicate_item(params, itf, socket.assigns)

    result =
      if form.source.valid?,
        do: AshPhoenix.Form.submit(form, params: item_params(params, itf, socket.assigns)),
        else: AshPhoenix.Form.submit(form, params: nil)

    case result do
      {:ok, _item_type} ->
        {:noreply,
         socket
         |> assign(:item_form, nil)
         |> load_definitions()
         |> put_flash(:info, gettext("Saved."))}

      {:error, form} ->
        {:noreply,
         socket
         |> assign(:item_form, %{itf | form: form})
         |> flash_values_not_synced(form)}
    end
  end

  # A change or submit from a form no longer open (cancelled in another tab).
  def handle_event(event, _params, socket) when event in ["item_type_validate", "item_type_save"],
    do: {:noreply, socket}

  def handle_event("item_type_move", %{"id" => id, "dir" => dir}, socket)
      when is_binary(id) and dir in ["up", "down"] do
    with %{} = item_type <- Map.get(socket.assigns.item_type_index, id),
         flex_id = item_type.flex_of_id,
         ids = socket.assigns.item_types |> Map.get(flex_id, []) |> Enum.map(& &1.id),
         index when is_integer(index) <- Enum.find_index(ids, &(&1 == id)),
         target = if(dir == "up", do: index - 1, else: index + 1),
         true <- target >= 0 and target < length(ids) do
      moved = ids |> List.delete_at(index) |> List.insert_at(target, id)

      {:noreply,
       reorder_children(
         socket,
         socket.assigns.item_types,
         flex_id,
         moved,
         gettext("Couldn't save the new order of item types.")
       )}
    else
      _ -> {:noreply, socket}
    end
  end

  # Deleting an item type, or a whole flexible field, removes the items editors
  # stored under it, so the screen counts them first and asks once. The count
  # lives in the socket, never in the client: confirming counts again and
  # shows the new number instead of deleting when it moved, and whether the
  # items are purged along with the type is decided here from that count.
  def handle_event("item_delete", %{"id" => id}, socket) when is_binary(id) do
    case deletable_items_owner(socket.assigns, id) do
      nil ->
        {:noreply, socket}

      {_kind, definition} ->
        {:noreply,
         socket
         |> assign(:item_form, nil)
         |> assign(:delete_confirm, %{
           id: id,
           counted: count_stored(socket.assigns, definition),
           changed?: false
         })}
    end
  end

  def handle_event(
        "item_delete_confirm",
        %{"id" => id},
        %{assigns: %{delete_confirm: %{id: id} = pending}} = socket
      )
      when is_binary(id) do
    with {kind, definition} <- deletable_items_owner(socket.assigns, id),
         counted when counted == pending.counted <- count_stored(socket.assigns, definition) do
      {:noreply, destroy_with_items(socket, kind, definition, counted)}
    else
      nil ->
        {:noreply, assign(socket, :delete_confirm, nil)}

      # The count moved since it was shown: show the new number and ask again.
      new_count ->
        {:noreply,
         assign(socket, :delete_confirm, %{pending | counted: new_count, changed?: true})}
    end
  end

  def handle_event("item_delete_confirm", _params, socket), do: {:noreply, socket}

  def handle_event("item_delete_cancel", _params, socket),
    do: {:noreply, assign(socket, :delete_confirm, nil)}

  # --- order (#1818) ---------------------------------------------------------

  # Pushed by the `Sortable` hook with one type's list in its new order.
  def handle_event("reorder", %{"order" => order}, socket) when is_list(order) do
    {:noreply, reorder(socket, order)}
  end

  # The arrow buttons: the same reorder, one step, from a keyboard or a screen
  # reader — dragging is the fast path, not the only one.
  def handle_event("move_field", %{"id" => id, "dir" => dir}, socket)
      when is_binary(id) and dir in ["up", "down"] do
    order =
      Enum.find_value(socket.assigns.grouped, [], fn {_scope, definitions} ->
        ids = Enum.map(definitions, & &1.id)
        if id in ids, do: ids
      end)

    index = Enum.find_index(order, &(&1 == id))
    target = if dir == "up", do: (index || 0) - 1, else: (index || 0) + 1

    if index && target >= 0 && target < length(order) do
      moved = order |> List.delete_at(index) |> List.insert_at(target, id)
      {:noreply, reorder(socket, moved)}
    else
      {:noreply, socket}
    end
  end

  # --- section layout (#2280) ------------------------------------------------

  # One row of a type's Sections panel, saved as its selects change. The type
  # and the section must be ones this page lists for this site: a stale page
  # or a hand-made event naming another site's type, or a section no field of
  # the type carries, writes nothing.
  def handle_event("section_layout", %{"scope" => scope, "name" => name} = params, socket)
      when is_binary(scope) and is_binary(name) do
    assigns = socket.assigns

    if CMS.can_create_field_section?(assigns.actor, %{}, tenant: assigns.current_org) do
      layout = if is_map(params["section"]), do: params["section"], else: %{}
      {:noreply, apply_section_layout(socket, scope, name, layout)}
    else
      {:noreply, put_flash(socket, :error, gettext("You can't change custom fields."))}
    end
  end

  @impl true
  def handle_async(:retype, {:ok, {:done, result}}, socket),
    do: {:noreply, retyped(socket, socket.assigns.retype, result)}

  # Raised or killed: whether it got as far as saving isn't known here, so the
  # list is read again.
  def handle_async(:retype, _stopped_or_exited, socket) do
    {:noreply,
     socket
     |> assign(:retype, nil)
     |> load_definitions()
     |> put_flash(
       :error,
       gettext(
         "The change stopped before it finished. Check the field's type in the list, then try again."
       )
     )}
  end

  # --- saving a definition (#3881) ---------------------------------------------

  # Saves the open form, `owner` being the assign that holds it. Validated first
  # so a widget the saved settings don't offer is dropped (`validate_definition/2`,
  # #2673); the submit then writes those params.
  defp save_definition(socket, owner, submitted) do
    %{form: base} = open = Map.fetch!(socket.assigns, owner)
    form = validate_definition(base, submitted)

    if retypes?(form) do
      retype = %{
        owner: owner,
        id: open.id,
        label: form.source.data.label,
        base: base,
        submitted: submitted,
        json_text?: json_text?(form),
        formats?: formats?(form),
        lost: nil,
        changed?: false,
        running?: false
      }

      socket
      |> put_open_form(owner, form)
      |> start_retype(retype, %{})
    else
      saved(socket, owner, AshPhoenix.Form.submit(form, params: nil))
    end
  end

  defp saved(socket, owner, {:ok, _definition}) do
    socket
    |> assign(owner, nil)
    |> load_definitions()
    |> put_flash(:info, gettext("Saved."))
  end

  defp saved(socket, owner, {:error, form}) do
    if stale?(save_errors(form)) do
      close_stale_form(socket, owner)
    else
      socket
      |> put_open_form(owner, form)
      |> flash_layout_not_kept(form)
      |> flash_values_not_synced(form)
    end
  end

  # The form was read from a definition that is no longer stored so (another
  # admin's save, or a rename that moved the formula, default or selection it
  # edits: `Changes.AttributesUnchangedSinceRead`), and no save of it can go
  # through.
  defp stale?(errors), do: Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

  defp close_stale_form(socket, owner) do
    socket
    |> assign(owner, nil)
    |> load_definitions()
    |> put_flash(
      :error,
      gettext(
        "Someone else changed this field while you were editing it, so nothing was changed. Open it again to see how it is now."
      )
    )
  end

  defp put_open_form(socket, :edit, form),
    do: socket |> update(:edit, &%{&1 | form: form}) |> assign_edit_builder()

  defp put_open_form(socket, :link_form, form),
    do: update(socket, :link_form, &%{&1 | form: form})

  # A save that would convert stored values. An invalid one writes nothing, so
  # it is submitted at once to show its errors.
  defp retypes?(%{source: %AshPhoenix.Form{type: :update, valid?: true, source: changeset}}),
    do: SyncFieldValues.converts?(changeset)

  defp retypes?(_form), do: false

  # Plain text made formatted, which keeps the type.
  defp formats?(%{source: %{source: changeset}}),
    do: not Ash.Changeset.changing_attribute?(changeset, :field_type)

  # Text that holds a JSON list or object converts to one that holds several
  # values only through `mix kiln.fields.convert`.
  defp json_text?(%{source: %{source: changeset}}) do
    changeset.data.field_type in [:text, :string] and changeset.data.multiple != true and
      (Ash.Changeset.get_attribute(changeset, :multiple) == true or
         Ash.Changeset.get_attribute(changeset, :field_type) == :group)
  end

  # The policy of the update is asked in the task, with the page's actor.
  defp start_retype(socket, retype, limits) do
    form = validate_definition(retype.base, Map.merge(retype.submitted, limits))
    save = fn -> with {:ok, _saved} <- AshPhoenix.Form.submit(form, params: nil), do: :ok end

    socket
    |> clear_flash()
    |> assign(:retype, %{retype | running?: true})
    |> GuardedAsync.start_detached(:retype, "custom_fields: a type change", save)
  end

  defp retyped(socket, retype, :ok),
    do: socket |> assign(:retype, nil) |> saved(retype.owner, {:ok, nil})

  defp retyped(socket, retype, {:error, form}) do
    errors = save_errors(form)

    cond do
      lost = Enum.find(errors, &match?(%FieldValuesWouldBeLost{}, &1)) ->
        assign(socket, :retype, %{
          retype
          | lost: lost,
            changed?: retype.lost != nil,
            running?: false
        })

      stale?(errors) ->
        socket |> assign(:retype, nil) |> close_stale_form(retype.owner)

      references_not_moved?(errors) ->
        socket
        |> assign(:retype, nil)
        |> put_flash(:error, references_not_moved_message())

      values_not_synced?(errors) ->
        socket
        |> assign(:retype, nil)
        |> put_flash(
          :error,
          gettext(
            "The stored values could not be checked, so nothing was changed. The server log says why."
          )
        )

      Enum.any?(errors, &match?(%{class: :forbidden}, &1)) ->
        socket
        |> assign(:retype, nil)
        |> put_flash(:error, gettext("You can't change custom fields."))

      true ->
        socket |> assign(:retype, nil) |> saved(retype.owner, {:error, form})
    end
  end

  defp save_errors(form) do
    form
    |> AshPhoenix.Form.raw_errors(for_path: :all)
    |> Map.values()
    |> List.flatten()
  end

  # A forged scope, a section the type doesn't carry or a value outside the
  # closed sets writes nothing.
  defp apply_section_layout(socket, scope, name, layout) do
    assigns = socket.assigns

    with {owner, definitions} <-
           Enum.find(assigns.grouped, fn {owner, _} -> owner_param(owner) == scope end),
         true <- name in section_names(definitions),
         {:ok, display} <- display_value(layout["display"], assigns, owner, name),
         {:ok, initially} <- initially_value(layout["initially"], assigns, owner, name) do
      save_section_layout(socket, owner, name, display, initially)
    else
      _ -> socket
    end
  end

  # --- section layout helpers (#2280) ----------------------------------------

  # A section back at the default (an accordion opening by the panel's own
  # heuristic) keeps no row: no row renders exactly that, and the field
  # sync export then carries only the sections that differ. Every save also
  # prunes the type's rows that no field names any more. Both read the type's
  # rows and fields now, not from this page: another admin may have added a
  # section (and set its layout) since it loaded.
  defp save_section_layout(socket, owner, name, display, initially) do
    opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

    result =
      with {:ok, rows} <- SectionLayouts.layouts(owner, opts),
           true <- written?(write_section_layout(rows, owner, name, display, initially, opts)) do
        SectionLayouts.prune(owner, opts)
      end

    socket = load_definitions(socket)

    if written?(result),
      do: socket,
      else: put_flash(socket, :error, gettext("Couldn't save the section layout."))
  end

  defp write_section_layout(rows, owner, name, display, initially, opts) do
    layout = %{display: display, initially: initially}

    case {Enum.find(rows, &(&1.name == name)), FieldSection.default?(layout)} do
      {nil, true} ->
        :ok

      {nil, false} ->
        owner
        |> owner_attrs()
        |> Map.merge(Map.put(layout, :name, name))
        |> CMS.create_field_section(opts)

      {row, true} ->
        CMS.destroy_field_section(row, opts)

      {row, false} ->
        CMS.update_field_section(row, layout, opts)
    end
  end

  # The field write rolled back because its section layout could not be kept
  # in step (`Errors.SectionLayoutNotKept`): the form shows no field error
  # for it, so say what failed.
  defp flash_layout_not_kept(socket, form) do
    not_kept? =
      form
      |> save_errors()
      |> layout_not_kept?()

    if not_kept?,
      do: put_flash(socket, :error, gettext("Couldn't save the section layout.")),
      else: socket
  end

  # The write rolled back because the values stored under the field could not
  # be rewritten with it (`Errors.FieldValuesNotSynced`, #3372): no field of
  # the form is wrong, so say what failed and that nothing changed. A rename
  # refused over what names the field, not over its values, says so (#3902).
  defp flash_values_not_synced(socket, form) do
    errors = save_errors(form)

    cond do
      references_not_moved?(errors) ->
        put_flash(socket, :error, references_not_moved_message())

      values_not_synced?(errors) ->
        put_flash(
          socket,
          :error,
          gettext(
            "Couldn't save the field: the values stored under it couldn't be rewritten, so nothing was changed."
          )
        )

      true ->
        socket
    end
  end

  defp references_not_moved?(errors),
    do: Enum.any?(errors, &match?(%FieldValuesNotSynced{subject: :references}, &1))

  defp references_not_moved_message,
    do:
      gettext(
        "Couldn't save the field: the permissions, saved views, list columns, patterns and other fields that name it couldn't be updated, so nothing was changed. The server log says why."
      )

  defp values_not_synced?(errors) when is_list(errors),
    do: Enum.any?(errors, &match?(%FieldValuesNotSynced{}, &1))

  defp values_not_synced?(error),
    do: error |> Ash.Error.to_error_class() |> Map.get(:errors, []) |> values_not_synced?()

  # Whether a refused field write was refused because its section's layout
  # could not be kept in step: a list of errors, or an Ash error of any class.
  defp layout_not_kept?(errors) when is_list(errors),
    do: Enum.any?(errors, &match?(%SectionLayoutNotKept{}, &1))

  defp layout_not_kept?(error),
    do: error |> Ash.Error.to_error_class() |> Map.get(:errors, []) |> layout_not_kept?()

  # A field delete refused (#3062): name the section layout when that was the
  # cause, as a save does.
  defp delete_failed_message(error) do
    cond do
      layout_not_kept?(error) -> layout_not_removed_message()
      values_not_synced?(error) -> values_not_removed_message()
      true -> gettext("Couldn't delete that field.")
    end
  end

  defp values_not_removed_message,
    do:
      gettext(
        "Couldn't delete that field: the values stored under it couldn't be removed, so nothing was changed."
      )

  defp layout_not_removed_message,
    do: gettext("Couldn't delete that field: its section's layout could not be removed with it.")

  defp written?(:ok), do: true
  defp written?({:ok, _}), do: true
  defp written?(_error), do: false

  # The sections in use on one type, in the order the editor shows them:
  # each at the place of its first field.
  defp section_names(definitions) do
    definitions
    |> Enum.map(& &1.section)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp layout_value(value, allowed) when is_binary(value) do
    case Enum.find(allowed, &(Atom.to_string(&1) == value)) do
      nil -> :error
      atom -> {:ok, atom}
    end
  end

  defp layout_value(_value, _allowed), do: :error

  # "Shown as" posts "" while it shows a display a newer release wrote
  # (#3293): a change of "Starts" alone keeps the display it renders as.
  defp display_value("", assigns, owner, name),
    do: {:ok, FieldSection.display_of(section_layout(assigns.field_sections, owner, name))}

  defp display_value(value, _assigns, _owner, _name),
    do: layout_value(value, FieldSection.displays())

  # The "Opens" select is disabled unless the section is an accordion, and a
  # disabled select posts nothing: the stored choice then stands, so it is
  # still there when the section is an accordion again. One this release
  # does not know (#3293) stands as the default it renders as: it can't be
  # written back.
  defp initially_value(nil, assigns, owner, name),
    do: {:ok, FieldSection.initially_of(section_layout(assigns.field_sections, owner, name))}

  defp initially_value(value, _assigns, _owner, _name),
    do: layout_value(value, FieldSection.initial_states())

  # A section's stored layout, or the default a section without a row has.
  defp section_layout(field_sections, owner, name) do
    field_sections
    |> Map.get(owner, [])
    |> Enum.find(%{display: :accordion, initially: :auto}, &(&1.name == name))
  end

  defp owner_attrs({:compiled, type}), do: %{content_type: type}
  defp owner_attrs({:dynamic, id}), do: %{type_definition_id: id}

  defp owner_param({:compiled, type}), do: to_string(type)
  defp owner_param({:dynamic, id}), do: "def:#{id}"

  defp field_section_owner(%{type_definition_id: nil, content_type: type}), do: {:compiled, type}
  defp field_section_owner(%{type_definition_id: id}), do: {:dynamic, id}

  defp display_options do
    [
      {gettext("Accordion: a heading that opens and closes"), "accordion"},
      {gettext("Fieldset: always open, under its heading"), "fieldset"},
      {gettext("Tab: one tab of the type's tab set"), "tab"}
    ]
  end

  defp initially_options do
    [
      {gettext("Automatically (open when it holds a value)"), "auto"},
      {gettext("Open (expanded)"), "expanded"},
      {gettext("Closed (collapsed)"), "collapsed"}
    ]
  end

  # --- conditions helpers (#2277) ---------------------------------------------

  defp with_conds(socket, ctx, fun) do
    assigns = socket.assigns

    if CMS.can_create_field_definition?(assigns.actor, %{}, tenant: assigns.current_org) do
      case conds_for(assigns, ctx) do
        {state, siblings} -> put_conds(socket, ctx, fun.(state, siblings))
        nil -> socket
      end
    else
      put_flash(socket, :error, gettext("You can't change custom fields."))
    end
  end

  defp conds_for(assigns, "create"), do: {assigns.conds, assigns.cond_siblings}
  defp conds_for(%{edit: %{} = edit}, "edit"), do: {edit.conds, edit.cond_siblings}
  defp conds_for(%{link_form: %{} = lf}, "link"), do: {lf.conds, lf.cond_siblings}
  defp conds_for(_assigns, _ctx), do: nil

  defp put_conds(socket, "create", state), do: assign(socket, :conds, state)

  defp put_conds(%{assigns: %{edit: %{} = edit}} = socket, "edit", state),
    do: assign(socket, :edit, %{edit | conds: state})

  defp put_conds(%{assigns: %{link_form: %{} = lf}} = socket, "link", state),
    do: assign(socket, :link_form, %{lf | conds: state})

  defp put_conds(socket, _ctx, _state), do: socket

  # The create form's rows follow the ticked types: the fields a rule may read
  # are the ones every ticked type has by that name and type.
  defp apply_create_conditions(socket, params, scopes) do
    socket =
      if scopes == socket.assigns.scopes and Map.has_key?(socket.assigns, :cond_siblings),
        do: socket,
        else:
          socket
          |> assign(:cond_siblings, create_siblings(socket.assigns, scopes))
          |> assign(:copy_siblings, copy_siblings(socket.assigns, scopes))

    conds =
      ConditionsBuilder.apply_params(
        socket.assigns.conds,
        params["conditions"],
        socket.assigns.cond_siblings
      )

    {assign(socket, :conds, conds), conds}
  end

  # `use` picks which siblings: `:cond`, the ones a condition may read, or
  # `:copy`, the ones a `:copy_of` default may name (`sibling_for?/2`).
  defp create_siblings(assigns, scopes, use \\ :cond)

  defp create_siblings(_assigns, [], _use), do: []

  defp create_siblings(assigns, scopes, use) do
    [first | rest] = Enum.map(scopes, &scope_siblings(&1, assigns.current_org, use))

    Enum.filter(first, fn s ->
      Enum.all?(rest, fn other ->
        Enum.any?(other, &(&1.name == s.name and &1.field_type == s.field_type))
      end)
    end)
  end

  defp scope_siblings("def:" <> id, org, use),
    do: cond_siblings(%{id: nil, type_definition_id: id}, org, nil, use)

  defp scope_siblings(type, org, use),
    do: cond_siblings(%{id: nil, content_type: String.to_existing_atom(type)}, org, nil, use)

  defp edit_siblings(assigns, id, use \\ :cond) do
    case Enum.find(assigns.definitions, &(&1.id == id)) do
      nil -> []
      definition -> cond_siblings(definition, assigns.current_org, definition.name, use)
    end
  end

  defp copy_siblings(assigns, scopes), do: create_siblings(assigns, scopes, :copy)

  # A group's sub-fields read each other; a reference's link fields carry no
  # conditions.
  defp link_siblings(assigns, parent_id, id, kind) when kind in [:group, :item],
    do: cond_siblings(%{id: id, group_of_id: parent_id}, assigns.current_org, nil)

  defp link_siblings(_assigns, _parent_id, _id, _kind), do: []

  # A condition reads the plain, public types. A `:copy_of` default copies
  # its own copy types, a Person (`:user`) field among them, and may name a
  # private field when it is private itself (`Validations.DefaultSource`;
  # `copyable/3` applies that half). Offering it the condition siblings left
  # a Person field, always private and never a condition's, nothing to copy
  # (#2786).
  defp sibling_for?(sibling, :cond),
    do: sibling.field_type in FieldDefinition.link_field_types() and not sibling.private

  defp sibling_for?(sibling, :copy), do: sibling.field_type in DynamicDefaults.copy_types()

  defp cond_siblings(scope, org, own_name, use \\ :cond) do
    scope =
      Map.merge(
        %{
          id: nil,
          content_type: nil,
          type_definition_id: nil,
          group_of_id: nil,
          link_of_id: nil
        },
        Map.take(scope, [:id, :content_type, :type_definition_id, :group_of_id, :link_of_id])
      )

    scope
    |> FieldCondition.siblings(org)
    |> Enum.filter(&sibling_for?(&1, use))
    |> Enum.reject(&(&1.name == own_name))
    |> Enum.sort_by(& &1.position)
  end

  # The rules for the params the resource validates. A type that carries none
  # (a group or computed field) sends both as nil so a stale row can't fail it.
  defp put_rules(params, _conds, type, _siblings) when type in ["group", "computed", "flexible"],
    do: Map.merge(params, %{"visible_when" => nil, "required_when" => nil})

  defp put_rules(params, conds, _type, siblings),
    do: Map.merge(params, ConditionsBuilder.rule_params(conds, siblings))

  defp put_link_rules(params, %{kind: kind, cond_siblings: siblings}, conds, type)
       when kind in [:group, :item],
       do: put_rules(params, conds, type, siblings)

  defp put_link_rules(params, _lf, _conds, _type), do: params

  # --- create helpers --------------------------------------------------------

  # Every form already validated, so a failure here is a write that raced this
  # one (another admin defining the same name a moment earlier). Earlier types
  # in the list keep their field; the flash says which, rather than implying
  # nothing happened.
  defp create_all(socket, forms) do
    result =
      Enum.reduce_while(forms, [], fn form, created ->
        case AshPhoenix.Form.submit(form, params: nil) do
          {:ok, definition} -> {:cont, [definition | created]}
          {:error, form} -> {:halt, {created, form}}
        end
      end)

    case result do
      {created, form} ->
        socket
        |> assign(:form, form)
        |> load_definitions()
        |> put_flash(:error, partial_create_message(created, socket.assigns.dynamic_types))

      created ->
        socket
        |> reset_create_form()
        |> load_definitions()
        |> put_flash(
          :info,
          ngettext("Field added.", "Field added to %{count} content types.", length(created))
        )
    end
  end

  defp partial_create_message([], _dynamic_types), do: gettext("Couldn't add that field.")

  defp partial_create_message(created, dynamic_types) do
    types =
      created
      |> Enum.reverse()
      |> Enum.map_join(", ", &group_heading(scope_key(&1), dynamic_types))

    gettext("Added to %{types} only — the next content type refused it.", types: types)
  end

  defp reset_create_form(socket) do
    socket
    |> assign(:form, create_form(socket.assigns.actor, socket.assigns.current_org))
    |> assign(:scopes, socket.assigns.default_scopes)
    |> assign(:scope_error, nil)
    |> assign(:name_edited?, false)
    |> assign(:builder, ComputedBuilder.new())
    |> assign(:conds, ConditionsBuilder.new())
    |> assign(
      :cond_siblings,
      create_siblings(socket.assigns, socket.assigns.default_scopes)
    )
    |> assign(:copy_siblings, copy_siblings(socket.assigns, socket.assigns.default_scopes))
  end

  # The machine name tracks the label until the admin types into the name
  # input; clearing that input hands it back to the label.
  defp name_edited?(target, params, edited?, as \\ "field_definition")

  defp name_edited?([as, "name"], params, _edited?, as),
    do: not blank?(params["name"])

  defp name_edited?(_target, _params, edited?, _as), do: edited?

  defp suggest_name(params),
    do: Map.put(params, "name", FieldDefinition.name_from_label(params["label"]))

  defp blank?(value), do: value in [nil, ""]

  # Both forms first ask what the field holds (R9): a value typed into each
  # record, or a connection to other records. A connection is a `:reference`
  # field, whose type picker the form then leaves out; going back to a value
  # starts from plain text. A post with no choice (an API-shaped submit)
  # keeps the type it names.
  defp apply_kind(%{"kind" => "relationship"} = params),
    do: Map.put(params, "field_type", "reference")

  defp apply_kind(%{"kind" => "value", "field_type" => "reference"} = params),
    do: Map.put(params, "field_type", "string")

  defp apply_kind(params), do: params

  # Every scope a type checkbox is rendered for.
  defp scope_values(assigns) do
    Enum.map(assigns.content_types, &to_string(&1.type)) ++
      Enum.map(assigns.dynamic_types, &"def:#{&1.definition.id}")
  end

  # A default typed for one field type means nothing for another — "abc" is no
  # number, and a select's default must be one of its options — so picking a
  # different type starts the default over (#1820).
  defp drop_default_on_type_change(%{"field_type" => type} = params, form)
       when is_binary(type) do
    if type == to_string(form[:field_type].value),
      do: params,
      else: Map.put(params, "default", "")
  end

  defp drop_default_on_type_change(params, _form), do: params

  # --- formula builder -------------------------------------------------------

  # The builder's values, samples and preview for the add form. A formula is
  # shared by every type ticked, so the value picker offers the fields of all
  # of them; the preview runs on the first.
  defp assign_create_builder(socket) do
    %{form: form, scopes: scopes, builder: builder} = socket.assigns

    if computed?(form) do
      {socket, ctx} =
        builder_ctx(socket, scopes, form[:compute].value, builder, own_name(form))

      assign(socket, :builder_ctx, ctx)
    else
      assign(socket, :builder_ctx, nil)
    end
  end

  defp assign_edit_builder(%{assigns: %{edit: edit}} = socket) do
    definition = Enum.find(socket.assigns.definitions, &(&1.id == edit.id))

    if definition && computed?(edit.form) do
      {socket, ctx} =
        builder_ctx(
          socket,
          [scope_param(definition)],
          edit.form[:compute].value,
          edit.builder,
          definition.name
        )

      assign(socket, :edit, %{edit | ctx: ctx})
    else
      socket
    end
  end

  # The name being typed on the add form, so the pickers can leave out a
  # computed field that already reads it.
  defp own_name(form) do
    case form[:name].value do
      name when is_binary(name) and name != "" -> name
      _blank -> nil
    end
  end

  defp builder_ctx(socket, scopes, compute, builder, own_name) do
    scope = List.first(scopes)
    {socket, documents} = samples(socket, scope)
    sample = Enum.find(documents, &(&1.id == builder.sample)) || List.first(documents)

    # The site's date, pinned as every other evaluation site pins one, so a
    # `today()` formula previews what a save made right now would store.
    today = Computed.Context.today()

    # Projected onto the type's current editable fields, as the write path
    # (`ApplyCustomFields`) and firing both do: a value left in the jsonb by a
    # field deleted since must not preview a result the save would never give.
    context =
      if sample,
        do:
          Computed.Context.from_document(
            sample,
            Map.take(
              sample.custom_fields || %{},
              editable_names(socket.assigns.definitions, scope)
            ),
            today
          ),
        else: sample_context(today)

    # The type's other computed fields, derived fresh in dependency order as
    # the save would — so a formula over one previews that field's value, not
    # whatever the sample stored last.
    others = other_computed(socket.assigns.definitions, scope, own_name)
    context = %{context | fields: Computed.derive(others, context, context.fields)}

    {socket,
     %{
       values: value_options(socket.assigns.definitions, scopes, own_name),
       samples: Enum.map(documents, &{sample_label(&1), &1.id}),
       sample: sample && sample.id,
       preview: ComputedBuilder.preview(compute, context),
       today: today,
       time_dependent?: Computed.time_dependent?(compute)
     }}
  end

  # The values a formula may reference: the document's own, this type's other
  # editable fields, then its other computed fields — less any that already
  # read this one, directly or through another, since referencing it would
  # close a loop the save refuses. A field sharing a document value's name is
  # reached as `field.<name>`.
  defp value_options(definitions, scopes, own_name) do
    in_scope =
      definitions
      |> Enum.filter(&(scope_param(&1) in scopes and &1.name != own_name))
      |> Enum.uniq_by(& &1.name)

    {computed, editable} = Enum.split_with(in_scope, &(&1.field_type == :computed))

    loops = if own_name, do: Computed.readers(computed, own_name), else: []

    computed = Enum.reject(computed, &(&1.name in loops))

    document = Enum.map(Computed.document_refs(), &{document_ref_label(&1), &1})

    Enum.reject(
      [
        {gettext("This document"), document},
        {gettext("Custom fields"), Enum.map(editable, &{&1.label, field_ref(&1.name)})},
        {gettext("Computed fields"), Enum.map(computed, &{&1.label, field_ref(&1.name)})}
      ],
      &match?({_group, []}, &1)
    )
  end

  defp other_computed(definitions, scope, own_name) do
    Enum.filter(
      definitions,
      &(&1.field_type == :computed and scope_param(&1) == scope and &1.name != own_name)
    )
  end

  defp field_ref(name),
    do: if(name in Computed.document_refs(), do: "field." <> name, else: name)

  defp document_ref_label("title"), do: gettext("Title")
  defp document_ref_label("slug"), do: gettext("Slug")
  defp document_ref_label("locale"), do: gettext("Language")
  defp document_ref_label("excerpt"), do: gettext("Summary")
  defp document_ref_label("body"), do: gettext("Body text")
  defp document_ref_label("seo_title"), do: gettext("SEO title")
  defp document_ref_label("seo_description"), do: gettext("SEO description")
  defp document_ref_label("seo_keywords"), do: gettext("SEO keywords")
  defp document_ref_label(ref), do: ref

  # A computed field's stored value is left out, along with any key no
  # definition declares: the preview derives the computed ones fresh.
  defp editable_names(definitions, scope) do
    for definition <- definitions,
        definition.field_type != :computed,
        scope_param(definition) == scope,
        do: definition.name
  end

  # A type's five most recently edited documents, read once per type per page
  # visit — the preview re-evaluates on every keystroke, but against these.
  defp samples(socket, nil), do: {socket, []}

  defp samples(%{assigns: %{samples: cache}} = socket, scope) do
    case Map.fetch(cache, scope) do
      {:ok, documents} ->
        {socket, documents}

      :error ->
        documents = load_samples(socket.assigns, scope)
        {assign(socket, :samples, Map.put(cache, scope, documents)), documents}
    end
  end

  defp load_samples(assigns, scope) do
    descriptor =
      case scope do
        "def:" <> id -> Enum.find(assigns.dynamic_types, &(&1.definition.id == id))
        type -> Enum.find(assigns.content_types, &(to_string(&1.type) == type))
      end

    if descriptor do
      ContentTypes.list!(descriptor,
        actor: assigns.actor,
        tenant: assigns.current_org,
        query: [sort: [updated_at: :desc], limit: 5]
      )
    else
      []
    end
  end

  defp sample_label(%{title: title}) when is_binary(title) and title != "", do: title
  defp sample_label(_document), do: gettext("Untitled")

  # What the preview runs on for a type with no content yet: enough body text
  # that reading time and word count say something.
  defp sample_context(today) do
    title = gettext("A sample title")

    %{
      document: %{
        "title" => title,
        "slug" => KilnCMS.Slug.slugify(title),
        "locale" => "en",
        "excerpt" => gettext("A short summary of the sample document."),
        "body" => String.duplicate(gettext("Sample body text for the preview. "), 80)
      },
      fields: %{},
      today: today
    }
  end

  # --- link-field helpers (R3) ---------------------------------------------

  defp find_link(socket, id) do
    socket.assigns.link_fields |> Map.values() |> List.flatten() |> Enum.find(&(&1.id == id))
  end

  defp link_create_form(actor, org, parent_id) do
    FieldDefinition
    |> AshPhoenix.Form.for_create(:create,
      actor: actor,
      tenant: org,
      as: "link_field",
      id: "link_field_new_#{parent_id}",
      params: %{"field_type" => "string"}
    )
    |> to_form()
  end

  defp link_edit_form(link, actor, org) do
    link
    |> AshPhoenix.Form.for_update(:update,
      actor: actor,
      tenant: org,
      as: "link_field",
      id: "link_field_#{link.id}"
    )
    |> to_form()
  end

  defp child_kind(:group), do: :group
  defp child_kind(_reference), do: :link

  # What a "Add a field/detail" button's parent is: a reference field (`:link`),
  # a group (`:group`) or an item type (`:item`, #2282), looked up in what this
  # page loaded for this site. `nil` for anything else.
  defp link_parent(assigns, parent_id) do
    if Map.has_key?(assigns.item_type_index, parent_id) do
      :item
    else
      case Enum.find(assigns.definitions, &(&1.id == parent_id)) do
        %{field_type: type} when type in [:reference, :group] -> child_kind(type)
        _other -> nil
      end
    end
  end

  defp link_kind(assigns, %{group_of_id: parent}) when not is_nil(parent),
    do: if(Map.has_key?(assigns.item_type_index, parent), do: :item, else: :group)

  defp link_kind(_assigns, _link), do: :link

  # The "Kind of value" choices of a sub-field form. An item's sub-fields may
  # be flexible fields in turn, until the depth cap; an existing flexible
  # sub-field keeps its own type in the list (its select is disabled).
  defp sub_field_type_options(assigns, :item, item_type_id, link) do
    item_type = Map.fetch!(assigns.item_type_index, item_type_id)

    depth =
      Map.get(assigns.flexible_depths, item_type.flex_of_id, FieldDefinition.max_flexible_depth())

    types =
      if depth < FieldDefinition.max_flexible_depth() or (link && link.field_type == :flexible),
        do: FieldDefinition.item_field_types(),
        else: FieldDefinition.item_field_types() -- [:flexible]

    Enum.map(types, &{type_label(&1), &1})
  end

  defp sub_field_type_options(_assigns, :group, _parent, _link),
    do: Enum.map(FieldDefinition.row_field_types(), &{type_label(&1), &1})

  defp sub_field_type_options(_assigns, _link, _parent, _detail), do: link_type_options()

  # The same option/default clean-up as a field's own form. A new link field
  # (or group sub-field) is pinned to the parent it was opened under and goes
  # to the end of its list; an edit never moves it.
  defp link_params(params, link_form, assigns \\ nil)

  defp link_params(params, %{id: nil, parent: parent_id, kind: kind}, assigns) do
    column = if kind in [:group, :item], do: "group_of_id", else: "link_of_id"

    params = params |> normalize() |> without_unique() |> Map.put(column, parent_id)

    case assigns do
      nil -> params
      assigns -> Map.put(params, "position", end_position(assigns.link_fields, parent_id))
    end
  end

  # An edit normalizes against the stored sub-field, as the top-level edit
  # does (#3409): a type with no default input keeps the default the API set
  # while the type stays the same (#2786), and the stored validation
  # constraints the form has no input for survive (#2780).
  defp link_params(params, link_form, _assigns) do
    params
    |> normalize(nil, link_form.form.source.data)
    |> without_unique()
    |> Map.drop(["link_of_id", "group_of_id"])
  end

  defp reorder_links(socket, parent_id, order),
    do:
      reorder_children(
        socket,
        socket.assigns.link_fields,
        parent_id,
        order,
        gettext("Couldn't save the new order of details.")
      )

  defp reorder_children(socket, children, parent_id, order, failure) do
    by_id = children |> Map.get(parent_id, []) |> Map.new(&{&1.id, &1})
    opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

    failed =
      order
      |> Enum.with_index()
      |> Enum.filter(fn {id, index} ->
        by_id[id].position != index and
          not match?({:ok, _}, CMS.update_field_definition(by_id[id], %{position: index}, opts))
      end)

    socket = load_definitions(socket)

    if failed == [], do: socket, else: put_flash(socket, :error, failure)
  end

  defp link_type_options do
    Enum.map(FieldDefinition.link_field_types(), &{type_label(&1), &1})
  end

  # --- item-type helpers (#2282) -----------------------------------------------

  defp item_create_form(actor, org, flex_id) do
    FieldDefinition
    |> AshPhoenix.Form.for_create(:create,
      actor: actor,
      tenant: org,
      as: "item_type",
      id: "item_type_new_#{flex_id}",
      params: %{"field_type" => "group"}
    )
    |> to_form()
  end

  defp item_edit_form(item_type, actor, org) do
    item_type
    |> AshPhoenix.Form.for_update(:update,
      actor: actor,
      tenant: org,
      as: "item_type",
      id: "item_type_#{item_type.id}"
    )
    |> to_form()
  end

  # The four things an item type takes from the form. A new one is pinned to
  # the flexible field it was opened under, is a group (always a list of
  # items), and goes to the end of its list; an edit never moves it.
  defp item_params(params, item_form, assigns \\ nil)

  defp item_params(params, %{id: nil, parent: flex_id}, assigns) do
    params
    |> Map.take(~w(label name help_text max_items))
    |> Map.merge(%{"field_type" => "group", "flex_of_id" => flex_id, "multiple" => "true"})
    |> then(fn params ->
      case assigns do
        nil -> params
        assigns -> Map.put(params, "position", end_position(assigns.item_types, flex_id))
      end
    end)
  end

  defp item_params(params, _item_form, _assigns),
    do: Map.take(params, ~w(label name help_text max_items))

  # One past the highest position under `parent_id`, not the count: a delete
  # leaves a gap, and the count then lands on a sibling's position (#2786).
  # The same rule `next_position/2` keeps for top-level fields.
  defp end_position(by_parent, parent_id) do
    by_parent
    |> Map.get(parent_id, [])
    |> Enum.map(& &1.position)
    |> Enum.max(fn -> -1 end)
    |> Kernel.+(1)
  end

  # The unique name of an item type is per flexible field; the database's
  # identity error names no input, so the name is checked here against the
  # item types this page lists for the field.
  defp refuse_duplicate_item(form, params, itf, assigns) do
    name = params["name"]

    taken? =
      assigns.item_types
      |> Map.get(itf.parent, [])
      |> Enum.any?(&(&1.name == name and &1.id != itf.id))

    if blank?(name) or not taken? do
      form
    else
      AshPhoenix.Form.add_error(
        form,
        Ash.Error.Changes.InvalidAttribute.exception(
          field: :name,
          message: gettext("is already an item type of this field")
        )
      )
    end
  end

  # The definition a delete asks about: an item type or a flexible field (top
  # level or an item's own sub-field) this page loaded for this site.
  defp deletable_items_owner(assigns, id) do
    case {Map.get(assigns.item_type_index, id), Map.get(assigns.flexible_index, id)} do
      {%{} = item_type, _flexible} -> {:item_type, item_type}
      {nil, %{} = flexible} -> {:flexible, flexible}
      {nil, nil} -> nil
    end
  end

  # How many stored items deleting `definition` removes, or `:unknown` when it
  # could not be counted (which the confirmation says rather than showing 0).
  defp count_stored(assigns, definition) do
    case FlexiblePath.count_stored(definition, assigns.current_org) do
      {:ok, count} -> count
      :error -> :unknown
    end
  end

  defp destroy_with_items(socket, kind, definition, counted) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    # Only an item type's destroy takes the flag, and only because the admin
    # was shown that items exist (or could not be counted) and confirmed.
    result =
      case kind do
        :item_type ->
          CMS.destroy_field_definition(definition, %{purge_items?: counted != 0},
            actor: actor,
            tenant: org
          )

        :flexible ->
          CMS.destroy_field_definition(definition, actor: actor, tenant: org)
      end

    case result do
      :ok ->
        socket
        |> assign(:delete_confirm, nil)
        |> assign(:edit, nil)
        |> load_definitions()
        |> put_flash(
          :info,
          if(kind == :item_type,
            do: gettext("Item type deleted."),
            else: gettext("Field deleted.")
          )
        )

      # The section layout, not the count, refused it (#3062): say so, and
      # close the dialog, since asking again would fail the same way. Only a
      # flexible field has a section; an item type's delete never gets here.
      # The stored values or items could not be removed (#3372): asking
      # again would fail the same way, so close the dialog too.
      {:error, error} ->
        cond do
          layout_not_kept?(error) ->
            socket
            |> assign(:delete_confirm, nil)
            |> put_flash(:error, layout_not_removed_message())

          values_not_synced?(error) ->
            socket
            |> assign(:delete_confirm, nil)
            |> put_flash(:error, items_not_removed_message(kind))

          true ->
            ask_again(socket, definition)
        end
    end
  end

  defp items_not_removed_message(:item_type),
    do:
      gettext(
        "Couldn't delete that item type: its items couldn't be removed, so nothing was changed."
      )

  defp items_not_removed_message(_flexible), do: values_not_removed_message()

  # Most likely an item saved since the count: show the number again.
  defp ask_again(socket, definition) do
    socket
    |> assign(:delete_confirm, %{
      id: definition.id,
      counted: count_stored(socket.assigns, definition),
      changed?: true
    })
    |> put_flash(:error, gettext("Couldn't delete that. Check the count and try again."))
  end

  # --- order helpers ---------------------------------------------------------

  # Positions are rewritten as 0, 1, 2… down one type's list, so the editor
  # shows the fields in exactly the order this list does. The order must be a
  # whole list as rendered — a stale page or a hand-made event that names some
  # other set of ids changes nothing.
  defp reorder(socket, order) do
    group =
      Enum.find_value(socket.assigns.grouped, fn {_scope, definitions} ->
        if Enum.sort(Enum.map(definitions, & &1.id)) == Enum.sort(order), do: definitions
      end)

    case group do
      nil ->
        load_definitions(socket)

      definitions ->
        by_id = Map.new(definitions, &{&1.id, &1})
        opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

        # Only the rows whose position moved are written.
        failed =
          order
          |> Enum.with_index()
          |> Enum.filter(fn {id, index} ->
            by_id[id].position != index and
              not match?(
                {:ok, _},
                CMS.update_field_definition(by_id[id], %{position: index}, opts)
              )
          end)

        socket = load_definitions(socket)

        if failed == [],
          do: socket,
          else: put_flash(socket, :error, gettext("Couldn't save the new order of fields."))
    end
  end

  # One past the last position on a type, so a new field is listed (and shown
  # in the editor) last.
  defp next_position(definitions, scope) do
    definitions
    |> Enum.filter(&(scope_param(&1) == scope))
    |> Enum.map(& &1.position)
    |> Enum.max(fn -> -1 end)
    |> Kernel.+(1)
  end

  # The ticked type checkboxes. The hidden `""` keeps the key present when every
  # box is cleared.
  defp selected_scopes(params) do
    params
    |> Map.get("scopes", [])
    |> List.wrap()
    |> Enum.reject(&blank?/1)
    |> Enum.uniq()
  end

  # A name already defined on any ticked type. The identities refuse it too,
  # but only at insert, one type at a time — and only after the types before it
  # were written.
  defp refuse_duplicates(form, params, scopes, assigns) do
    name = params["name"]

    # A field of an unknown type (#2605) still holds its name on its type.
    taken_on =
      (assigns.definitions ++ assigns.unknown_type)
      |> Enum.filter(&(&1.name == name and scope_param(&1) in scopes))
      |> Enum.map(&group_heading(scope_key(&1), assigns.dynamic_types))

    if blank?(name) or taken_on == [] do
      form
    else
      # Translated here: resource messages reach `translate_error/1` as msgids
      # of the untranslated "errors" domain, so this one falls back to itself.
      message = gettext("is already a field on %{types}", types: Enum.join(taken_on, ", "))

      AshPhoenix.Form.add_error(
        form,
        Ash.Error.Changes.InvalidAttribute.exception(field: :name, message: message)
      )
    end
  end

  # --- data ------------------------------------------------------------------

  # The edit form's condition rows. A rule naming a sibling of an unknown
  # type (#2605) can't be shown as rows (the field picker offers no such
  # field, and re-posting would rewrite it), so it is kept as stored.
  defp edit_conds(assigns, id) do
    definition = Enum.find(assigns.definitions, &(&1.id == id))

    held =
      for unknown <- assigns.unknown_type,
          definition,
          is_nil(FieldDefinition.parent_id(unknown)),
          scope_key(unknown) == scope_key(definition),
          do: unknown.name

    definition |> ConditionsBuilder.new() |> ConditionsBuilder.hold(held)
  end

  # The resource refuses to delete a field another field's condition reads
  # (`Validations.FieldCondition`); asked first, so the flash can say which.
  defp refuse_if_read(definition, org) do
    case FieldCondition.dependents(definition, org) do
      [] -> :ok
      dependents -> {:read_by, Enum.map_join(dependents, ", ", & &1.label)}
    end
  end

  defp load_definitions(socket) do
    # The item types of a flexible field (#2282) are listed under it, and their
    # sub-fields under them (as a group's are, keyed by the item type).
    {item_types, rows} =
      Enum.split_with(
        CMS.list_field_definitions!(
          actor: socket.assigns.actor,
          tenant: socket.assigns.current_org,
          query: [sort: [position: :asc, name: :asc]],
          context: FieldDefinition.all_types_context()
        ),
        &FieldDefinition.item_type?/1
      )

    # Link fields (R3) are listed under their reference field, and a
    # group's sub-fields under their group — not as fields of a type.
    {links, definitions} = Enum.split_with(rows, &(not is_nil(FieldDefinition.parent_id(&1))))

    # A link field or sub-field of an unknown type (#2605) is listed with the
    # other unknown-type fields, under its parent's name: its parent's editor
    # offers only the types this release has.
    {unknown_links, links} = Enum.split_with(links, &FieldDefinition.unknown_type?/1)

    # A definition whose content type no longer exists (#1770) is listed on
    # its own, with only a delete: nothing renders, validates or delivers it,
    # and it cannot be saved back while it points at nothing.
    {orphaned, definitions} = Enum.split_with(definitions, &FieldDefinition.orphaned?/1)

    # So is one whose field type this release does not know (#2605): the
    # editor and delivery skip it, its values are kept, and it cannot be
    # edited or reordered — only deleted.
    {unknown_type, owned} = Enum.split_with(definitions, &FieldDefinition.unknown_type?/1)
    definitions = orphaned ++ owned

    grouped =
      owned
      |> Enum.group_by(&scope_key/1)
      |> Enum.sort_by(fn {scope, _definitions} ->
        group_heading(scope, socket.assigns.dynamic_types)
      end)

    socket
    |> assign(:definitions, definitions)
    # Every section heading in use on the site, offered as the section
    # input's suggestions so a second field files under the same spelling.
    |> assign(
      :section_names,
      definitions
      |> Enum.map(& &1.section)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()
    )
    |> assign(:link_fields, Enum.group_by(links, &FieldDefinition.parent_id/1))
    |> assign(:item_types, Enum.group_by(item_types, & &1.flex_of_id))
    |> assign(:item_type_index, Map.new(item_types, &{&1.id, &1}))
    |> assign_flexible_index(owned ++ links, item_types)
    |> assign(:grouped, grouped)
    # Each type's section layouts (#2280), by owner, for its Sections panel.
    |> assign(
      :field_sections,
      CMS.list_field_sections!(actor: socket.assigns.actor, tenant: socket.assigns.current_org)
      |> Enum.group_by(&field_section_owner/1)
    )
    |> assign(:orphaned, Enum.sort_by(orphaned, &{to_string(&1.content_type), &1.name}))
    |> assign(:unknown_type, unknown_type ++ unknown_links)
    |> assign_selection_catalog(owned)
  end

  # Every flexible field this site's page lists, top-level or an item's
  # sub-field, by id; and how deep each sits (1 for a top-level one), which
  # decides whether a new sub-field of its item types may be flexible too.
  defp assign_flexible_index(socket, rows, item_types) do
    flexible = for %{field_type: :flexible} = row <- rows, into: %{}, do: {row.id, row}
    items = Map.new(item_types, &{&1.id, &1})

    socket
    |> assign(:flexible_index, flexible)
    |> assign(
      :flexible_depths,
      Map.new(flexible, fn {id, field} -> {id, flexible_depth(field, flexible, items, 1)} end)
    )
  end

  # A chain longer than this is malformed; stop rather than loop.
  defp flexible_depth(_field, _flexible, _items, depth) when depth > 10, do: depth

  defp flexible_depth(%{group_of_id: nil}, _flexible, _items, depth), do: depth

  defp flexible_depth(%{group_of_id: item_id}, flexible, items, depth) do
    with %{flex_of_id: owner_id} <- Map.get(items, item_id),
         %{} = owner <- Map.get(flexible, owner_id) do
      flexible_depth(owner, flexible, items, depth + 1)
    else
      _broken -> depth
    end
  end

  # What the "Which records can be picked" step offers (#2285): the site's tags
  # and categories (the first `@selection_limit` by name) and, per target type,
  # the fields a condition may compare. Read with the definitions, not per
  # keystroke.
  @selection_limit 200

  defp named_taxonomy(owned) do
    entries =
      for %{field_type: :reference, selection: %{} = selection} <- owned,
          {_type, %{} = entry} <-
            Map.get(KilnCMS.CMS.ReferenceSelection.normalize(selection), "by_type", %{}),
          do: entry

    tags = entries |> Enum.flat_map(&List.wrap(&1["tags_any"])) |> Enum.uniq()
    categories = entries |> Enum.map(& &1["category"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    {tags, categories}
  end

  defp assign_selection_catalog(socket, owned) do
    %{actor: actor, current_org: org} = socket.assigns
    opts = [actor: actor, tenant: org, query: [sort: [name: :asc], limit: @selection_limit]]

    types = org |> ContentTypes.options() |> Enum.map(fn {label, name} -> {name, label} end)

    fields =
      for {name, _label} <- types, into: %{} do
        key =
          case ContentTypes.get(name, org) do
            %{source: :dynamic, definition: %{id: id}} -> {:dynamic, id}
            %{type: type} -> {:compiled, type}
            _gone -> nil
          end

        {name,
         for(
           d <- owned,
           scope_key(d) == key,
           KilnCMS.CMS.ReferenceSelection.equality_field?(d),
           do: %{name: d.name, label: d.label || d.name, field_type: d.field_type}
         )}
      end

    # Ids a stored selection names always resolve to their real names, even
    # past the first page of the lists.
    {tag_ids, category_ids} = named_taxonomy(owned)
    extra = fn ids -> [actor: actor, tenant: org, query: [filter: [id: [in: ids]]]] end

    first_tags = CMS.list_tags!(opts)
    first_categories = CMS.list_categories!(opts)

    tags = first_tags ++ if(tag_ids == [], do: [], else: CMS.list_tags!(extra.(tag_ids)))

    categories =
      first_categories ++
        if(category_ids == [], do: [], else: CMS.list_categories!(extra.(category_ids)))

    assign(socket, :selection_catalog, %{
      tags: tags |> Enum.uniq_by(& &1.id) |> Enum.map(&{&1.id, &1.name}),
      categories: categories |> Enum.uniq_by(& &1.id) |> Enum.map(&{&1.id, &1.name}),
      types: Map.new(types),
      fields: fields,
      limit: @selection_limit,
      too_many: %{
        "category" => more_than_cap?(first_categories, &CMS.list_categories!/1, actor, org),
        "tag" => more_than_cap?(first_tags, &CMS.list_tags!/1, actor, org)
      }
    })
  end

  # Whether the site has more tags (or categories) than the picker's filter
  # select lists (#3224). Only a full first page can be past the cap, so a
  # small site pays no extra read.
  defp more_than_cap?(first_page, _list, _actor, _org)
       when length(first_page) < @selection_limit,
       do: false

  defp more_than_cap?(_first_page, list, actor, org) do
    cap = KilnCMS.CMS.ReferenceSelection.filter_option_cap()

    length(list.(actor: actor, tenant: org, query: [select: [:id], limit: cap + 1])) > cap
  end

  # Where a field of an unknown type (#2605) sits: its type, or for a link
  # field or sub-field, its parent field.
  defp unknown_owner(definition, definitions, dynamic_types) do
    case FieldDefinition.parent_id(definition) do
      nil ->
        group_heading(scope_key(definition), dynamic_types)

      parent_id ->
        case Enum.find(definitions, &(&1.id == parent_id)) do
          %{label: label} -> label
          nil -> gettext("a field that is gone")
        end
    end
  end

  # A definition's owner: a compiled content type XOR a dynamic one — or, for
  # an orphan, the stored name of a type that is gone.
  defp scope_key(%{type_definition_id: nil, content_type: content_type} = definition) do
    if FieldDefinition.orphaned?(definition),
      do: {:orphaned, to_string(content_type)},
      else: {:compiled, content_type}
  end

  defp scope_key(%{type_definition_id: id}), do: {:dynamic, id}

  # The same owner, as the type checkbox's value. An orphan's owner has no
  # checkbox, so its value matches none.
  defp scope_param(definition) do
    case scope_key(definition) do
      {:compiled, type} -> to_string(type)
      {:dynamic, id} -> "def:#{id}"
      {:orphaned, name} -> "orphaned:#{name}"
    end
  end

  defp group_heading({:compiled, type}, _dynamic_types), do: content_type_label(type)

  defp group_heading({:dynamic, id}, dynamic_types) do
    case Enum.find(dynamic_types, &(&1.definition.id == id)) do
      %{label: label} -> label
      # Field of an archived dynamic type — still listed, just tagged as such.
      _ -> gettext("Archived type")
    end
  end

  defp create_form(actor, org),
    do:
      FieldDefinition
      |> AshPhoenix.Form.for_create(:create, actor: actor, tenant: org, as: "field_definition")
      |> to_form()

  defp edit_form(id, actor, org) do
    case CMS.get_field_definition(id, actor: actor, tenant: org) do
      {:ok, definition} -> {:ok, update_form(definition, id, actor, org)}
      {:error, _not_found} -> :error
    end
  end

  defp update_form(definition, id, actor, org) do
    definition
    |> AshPhoenix.Form.for_update(:update,
      actor: actor,
      tenant: org,
      as: "field_definition",
      # The add form is always on the page and also submits as
      # `field_definition[...]`; the same param names are fine, but without its
      # own id prefix both render `id="field_definition_label"` and every other
      # input twice, so labels and DOM patching target the add form's inputs.
      id: "edit_field_definition_#{id}"
    )
    |> to_form()
  end

  # Options are entered one-per-line (or comma-separated) in a textarea and
  # stored as a string array. Split, trim and drop blanks before they reach the
  # attribute. `scope` — one ticked type, or nil for the edit form, which never
  # moves a field — is unpacked into `content_type` XOR `type_definition_id`
  # here.
  #
  # The options and the default are only on the form for the types that use
  # them (#1819, #1820). Their inputs leave the page when another type is
  # picked, so whatever they held is dropped here rather than saved unseen: a
  # field that is no longer a select keeps no options, and a type with no
  # default keeps none. A select's default must still be one of its options.
  # The editor input (#2284) is held to what the settings offer after the
  # form validates (`validate_definition/2`), not here. `record` is the
  # stored definition being edited, nil for a new one. A type this form has
  # no default input for keeps the default it already has (set through the
  # API, say) while the type stays the same (#2786): the input was never on
  # the page, so its absence from the params says nothing.
  defp normalize(params, scope \\ nil, record \\ nil, catalog \\ %{}) do
    type = params["field_type"]
    pairs = if type in [nil, "select"], do: parse_option_pairs(params["options"]), else: []
    options = Enum.map(pairs, &elem(&1, 0))
    labels = for {value, label} <- pairs, label != nil, into: %{}, do: {value, label}

    default =
      cond do
        is_nil(type) -> params["default"]
        type not in @default_types -> kept_default(record, type)
        type == "select" and params["default"] not in options -> nil
        true -> params["default"]
      end

    params
    |> Map.drop(["scopes", "conditions"])
    # What a type change may lose is confirmed here, never named by the client.
    |> Map.drop(["remove_at_most", "rewrite_at_most"])
    |> Map.put("options", options)
    |> Map.put("option_labels", labels)
    |> Map.put("default", default)
    |> blank_source()
    |> unpack_validation(record)
    |> keep_unknown(record)
    |> unpack_targets()
    |> unpack_selection(catalog)
    |> unpack_sources_limit()
    |> unpack_inverse()
    |> unpack_widget()
    |> unpack_scope(scope)
  end

  # A setting a newer release wrote (#3890) is shown with its stored text
  # selected, and that text posted back is no input: the write is strict, and
  # what is left out of it keeps its stored value. So are the settings whose
  # inputs that value hides or decides: the constraints of an unknown text
  # format, and the default beside an unknown source. Choosing a value this
  # release knows, or another type, posts all of them as ever.
  defp keep_unknown(params, nil), do: params

  defp keep_unknown(params, record) do
    record
    |> FieldDefinition.unknown_settings()
    |> Enum.reduce(params, fn setting, params ->
      key = Atom.to_string(setting)
      stored = to_string(Map.get(record, setting))

      if Map.get(params, key, stored) == stored,
        do: params |> Map.delete(key) |> keep_beside(setting, record),
        else: params
    end)
  end

  defp keep_beside(params, setting, record) do
    same_type? = Map.get(params, "field_type") in [nil, to_string(record.field_type)]

    cond do
      not same_type? -> params
      # Only a text field's constraints depend on its format.
      setting == :format and record.field_type == :text -> Map.delete(params, "validation")
      setting == :default_source -> Map.drop(params, ["default", "default_field"])
      true -> params
    end
  end

  # The default widget's card (#2284) posts `""`, which is no widget stored.
  defp unpack_widget(%{"widget" => ""} = params), do: Map.put(params, "widget", nil)
  defp unpack_widget(params), do: params

  # The widget cards (#2284) are only those the field's settings offer, and
  # change with them: a card checked before a retype, a `multiple` flip or a
  # switch to rich text leaves the page, so a widget the validated settings no
  # longer offer is dropped and the form validated again, rather than refused
  # on save. Asked of the form's own changeset (`ClearWidget.allowed/1`), as
  # the save's `Validations.FieldWidget` asks, so a plugin type's `widgets/1`
  # sees the whole definition on the page and on save alike (#2883).
  defp validate_definition(form, params) do
    form = AshPhoenix.Form.validate(form, params)
    widget = params["widget"]

    if is_binary(widget) and widget not in ClearWidget.allowed(form.source.source),
      do: AshPhoenix.Form.validate(form, Map.put(params, "widget", nil)),
      else: form
  end

  # The widget subject for a rendered form: the whole definition its last
  # validation would store, which is what save asks the allow-list (#2883).
  defp form_widget_subject(%Phoenix.HTML.Form{source: %AshPhoenix.Form{} = source}),
    do: ClearWidget.definition(source.source)

  # The Validation fieldset posts every constraint as text (#2276). Blank
  # ones are dropped, numbers parsed, and the keys that mean nothing for the
  # chosen type left out — its inputs leave the page on a type change, and
  # `Validations.FieldConstraints` refuses what is stale. A value that is no
  # number stays text, so the save names the input it is wrong in. Without a
  # type in the params the constraints are left as they were. A key the type
  # takes but the form did not post at all keeps the edited definition's
  # stored value (#2780), so a constraint set through the API or field sync
  # is never dropped by a form that doesn't show it; a blank input is still
  # posted, so clearing one clears it.
  defp unpack_validation(%{"field_type" => type} = params, record) when is_binary(type) do
    allowed = FieldConstraints.allowed_keys(type_atom(type), format_atom(params["format"]))

    allowed =
      if params["multiple"] in [true, "true"], do: allowed -- ["unique"], else: allowed

    posted = if is_map(params["validation"]), do: params["validation"], else: %{}
    stored = FieldConstraints.normalize(record && record.validation)

    validation =
      for key <- allowed,
          {:ok, value} <- [posted_or_stored(key, type, posted, stored)],
          into: %{},
          do: {key, value}

    validation =
      if Map.has_key?(validation, "pattern"),
        do: validation,
        else: Map.delete(validation, "pattern_message")

    Map.put(params, "validation", validation)
  end

  defp unpack_validation(params, _record), do: params

  defp posted_or_stored(key, type, posted, stored) do
    if Map.has_key?(posted, key),
      do: constraint_value(key, type, posted[key]),
      else: Map.fetch(stored, key)
  end

  defp constraint_value("unique", _type, value),
    do: if(value in [true, "true"], do: {:ok, true}, else: :error)

  defp constraint_value(key, type, value) when key in ["min", "max"] and is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" -> :error
      type == "integer" -> {:ok, number(Integer.parse(value), value)}
      true -> {:ok, number(Float.parse(value), value)}
    end
  end

  defp constraint_value(key, _type, value)
       when key in ["min_length", "max_length"] and is_binary(value) do
    value = String.trim(value)
    if value == "", do: :error, else: {:ok, number(Integer.parse(value), value)}
  end

  defp constraint_value(key, _type, value) when key in ["pattern", "pattern_message"] do
    if is_binary(value) and String.trim(value) != "", do: {:ok, value}, else: :error
  end

  # A palette is posted as text, colors separated by commas or whitespace
  # (#2434); a stray token stays in, so the save names the palette input.
  defp constraint_value("palette", _type, value) when is_binary(value) do
    case String.split(value, [",", " ", "\n", "\t", ";"], trim: true) do
      [] -> :error
      colors -> {:ok, colors}
    end
  end

  # A JSON Schema is posted as JSON text; text that does not parse stays text,
  # so the save refuses it beside the input.
  defp constraint_value("json_schema", _type, value) when is_binary(value) do
    text = String.trim(value)

    cond do
      text == "" ->
        :error

      byte_size(text) > KilnCMS.CMS.FieldSchema.max_bytes() * 2 ->
        {:ok, text}

      true ->
        case Jason.decode(text) do
          {:ok, %{} = schema} -> {:ok, schema}
          _unparsed -> {:ok, text}
        end
    end
  end

  defp constraint_value(_key, _type, value) when is_number(value), do: {:ok, value}
  defp constraint_value(_key, _type, _value), do: :error

  defp number({number, ""}, _text), do: number
  defp number(_unparsed, text), do: text

  # The registered type (core, built-in or plugin) a posted name is, so every
  # type `FieldConstraints.allowed_keys/2` speaks about gets its constraints
  # (#2780: a hand-kept list left `:slug` out, and its `unique` with it).
  # Never a new atom: a name no type is registered under reads as `:other`.
  defp type_atom(type) when is_binary(type),
    do: Enum.find(FieldTypes.names(), :other, &(Atom.to_string(&1) == type))

  defp format_atom("plain"), do: :plain
  defp format_atom(_other), do: :rich

  # A detail on a connection or a field in a group is never unique.
  defp without_unique(%{"validation" => %{} = validation} = params),
    do: Map.put(params, "validation", Map.delete(validation, "unique"))

  defp without_unique(params), do: params

  # Emptying the other side's name removes the reverse list (R4), so its
  # machine name goes with it rather than standing alone.
  defp unpack_inverse(%{"inverse_label" => label} = params) when label in [nil, ""],
    do: Map.put(params, "inverse_name", nil)

  defp unpack_inverse(params), do: params

  # How many records may link to one target, asked as a choice (R1b, R9):
  # any number, only one, or a number the admin types. Only the last keeps
  # the typed `max_sources`.
  defp unpack_sources_limit(%{"sources_limit" => "any"} = params),
    do: Map.put(params, "max_sources", nil)

  defp unpack_sources_limit(%{"sources_limit" => "one"} = params),
    do: Map.put(params, "max_sources", "1")

  defp unpack_sources_limit(params), do: params

  # The "Links to" checkboxes post one list (`target_types[]`, with a leading
  # blank so unticking them all still posts). One ticked type is stored as the
  # documented single `target_type`; several as `target_types` (R2). Exactly
  # one of the two is ever set, which `Validations.ReferenceTarget` requires.
  # Absent — the field is not a reference, so no checkboxes rendered — leaves
  # both as they were.
  defp unpack_targets(%{"target_types" => picked} = params) do
    case picked |> List.wrap() |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq() do
      [only] -> params |> Map.put("target_type", only) |> Map.put("target_types", [])
      types -> params |> Map.put("target_type", nil) |> Map.put("target_types", types)
    end
  end

  defp unpack_targets(params), do: params

  # The step's `sel` inputs, as the `selection` map (#2285); the resource
  # judges it. Cast values by the target types' fields in the catalog.
  defp unpack_selection(params, catalog) do
    targets =
      FieldDefinition.reference_targets(%{
        target_type: params["target_type"],
        target_types: params["target_types"] || []
      })

    KilnCMSWeb.FieldSelection.unpack(params, targets, Map.get(catalog, :fields, %{}))
  end

  # The options textarea: one option per line, or several on a line split by
  # commas, as before labels existed. A line holding `value | Label` is one
  # option with a label (`option_labels`) — the label may hold commas, which
  # is why such a line is never split.
  defp parse_option_pairs(options) when is_binary(options) do
    options
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case String.split(line, "|", parts: 2) do
        [value, label] -> [{String.trim(value), blank_to_nil(String.trim(label))}]
        [line] -> line |> String.split(",") |> Enum.map(&{String.trim(&1), nil})
      end
    end)
    |> Enum.reject(&(elem(&1, 0) == ""))
    |> Enum.uniq_by(&elem(&1, 0))
  end

  defp parse_option_pairs(_options), do: []

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text

  # Whether the options textarea applies: a `:select` field is the only type
  # that reads `options` (#1819).
  defp select?(form), do: to_string(form[:field_type].value) == "select"

  # Whether the default-value input applies (#1820).
  defp default?(form), do: to_string(form[:field_type].value) in @default_types

  defp kept_default(%{field_type: stored, default: default}, type) when is_atom(stored),
    do: if(to_string(stored) == type, do: default)

  defp kept_default(_record, _type), do: nil

  # Whether the reference-target select applies to the form's current type.
  defp reference?(form), do: to_string(form[:field_type].value) == "reference"

  # Whether the Conditions disclosure applies: not to a group or a flexible
  # field as a whole, or a computed field (`Validations.FieldCondition`).
  defp conditions?(form),
    do: to_string(form[:field_type].value) not in ["group", "computed", "flexible"]

  # Whether the form is for a flexible field (#2282).
  defp flexible?(form), do: to_string(form[:field_type].value) == "flexible"

  # A flexible field's own type cannot be changed, and no other field can become
  # one (`Validations.FlexibleRetype`): the edit form's picker leaves it out of
  # every field but a flexible one, and disables the select there.
  defp edit_type_options(field_types, %{field_type: :flexible}),
    do: value_type_options(field_types)

  defp edit_type_options(field_types, _definition),
    do: value_type_options(field_types -- [:flexible])

  # Whether the compute-formula textarea applies (a `:computed` field, #429).
  defp computed?(form), do: to_string(form[:field_type].value) == "computed"

  defp unpack_scope(params, nil), do: params

  defp unpack_scope(params, "def:" <> id),
    do: params |> Map.put("type_definition_id", id) |> Map.put("content_type", nil)

  defp unpack_scope(params, type),
    do: params |> Map.put("content_type", type) |> Map.put("type_definition_id", nil)

  # Textarea value for the options field: the stored list joined by newlines.
  # The textarea's text for the stored options: `value | Label` for an option
  # with a label, the bare value otherwise.
  defp options_text(form) do
    labels =
      case form[:option_labels].value do
        %{} = labels -> labels
        _none -> %{}
      end

    case form[:options].value do
      list when is_list(list) -> Enum.map_join(list, "\n", &option_line(&1, labels))
      str when is_binary(str) -> str
      _ -> ""
    end
  end

  defp option_line(value, labels) do
    case Map.get(labels, value) do
      nil -> value
      label -> "#{value} | #{label}"
    end
  end

  # `{label, value}` pairs for the default-value select.
  defp option_choices(form) do
    for {value, label} <- form |> options_text() |> parse_option_pairs(),
        do: {label || value, value}
  end

  # The options as an admin reads them in the list: the label, with the stored
  # value beside it when they differ.
  defp options_summary(definition) do
    Enum.map_join(definition.options, ", ", fn value ->
      case FieldDefinition.option_label(definition, value) do
        ^value -> value
        label -> "#{label} (#{value})"
      end
    end)
  end

  # Core types humanize; plugin field types carry their own label.
  defp type_label(:flexible), do: gettext("Flexible content")

  defp type_label(type) do
    case KilnCMS.CMS.FieldTypes.get(type) do
      nil -> Phoenix.Naming.humanize(type)
      module -> module.label()
    end
  end

  # What the selected type holds and what it is for, shown under the picker.
  # The form's value is an atom until the first change event and a string after
  # it; it is matched against the registered names rather than turned into an
  # atom, since it arrives from the client.
  defp type_description(value, field_types) do
    case Enum.find(field_types, &(to_string(&1) == to_string(value))) do
      nil -> nil
      type -> core_type_description(type) || plugin_type_description(type)
    end
  end

  defp core_type_description(:string),
    do: gettext("A single line of text. For short values like a subtitle, a SKU or a byline.")

  defp core_type_description(:text),
    do: gettext("Several lines of plain text. For notes, a summary or a postal address.")

  defp core_type_description(:integer),
    do: gettext("A whole number. For a count, a quantity, a rank or a year.")

  defp core_type_description(:float),
    do: gettext("A number that can have decimals. For a weight, a measurement or a score.")

  defp core_type_description(:boolean),
    do: gettext("A yes-or-no checkbox. For a flag such as “Featured” or “In stock”.")

  defp core_type_description(:date),
    do:
      gettext(
        "A calendar date with no time of day. For a deadline, a birthday or a release date."
      )

  defp core_type_description(:datetime),
    do: gettext("A date and a time of day. For when something opens, happened or expires.")

  defp core_type_description(:url),
    do: gettext("A web address. For a link to an external site, a source or a download.")

  defp core_type_description(:select),
    do:
      gettext(
        "One choice from a fixed list, which you type into Options below. For a size, a status or a category."
      )

  defp core_type_description(:media),
    do:
      gettext(
        "An image from the media library — one, or a whole gallery. For a hero image, a logo or a set of product shots."
      )

  defp core_type_description(:reference),
    do:
      gettext(
        "A link to other content — one record or a list, of the type you pick below. For a related article, an author or a parent product."
      )

  defp core_type_description(:user),
    do:
      gettext(
        "A person with an account on this site — an admin, editor or viewer. Always private: only editors and admins see it."
      )

  defp core_type_description(:group),
    do:
      gettext(
        "Structured rows, each with the same typed fields — one, or a list. For dosages with an amount and a unit, or a product's specifications."
      )

  defp core_type_description(:flexible),
    do:
      gettext(
        "An ordered list of items of different kinds — a hero, a quote, a feature grid — each kind with its own fields and settings. The items are data with settings, not page layout: your theme decides how they look. Add the kinds once the field is saved."
      )

  defp core_type_description(:geolocation),
    do:
      gettext(
        "A point on a map: latitude, longitude and zoom. For a shop, a venue or where a photo was taken."
      )

  defp core_type_description(:computed),
    do:
      gettext(
        "Worked out from a formula on every save, so editors can't type into it. For a reading time or a code built from the title."
      )

  defp core_type_description(:datetime_range),
    do:
      gettext(
        "A start and an end, in a time zone, optionally all day. A content type with one of these is an event and gets a calendar feed."
      )

  defp core_type_description(:recurrence),
    do:
      gettext(
        "How often an event repeats, such as every Tuesday. Use it alongside a date & time range, which says when it starts."
      )

  defp core_type_description(_type), do: nil

  # Plugin types describe themselves; `description/0` is optional in the
  # contract, so a hand-rolled type without it shows nothing.
  defp plugin_type_description(type) do
    module = KilnCMS.CMS.FieldTypes.get(type)

    # `Code.ensure_loaded?` first, like every other probe of an optional
    # FieldType callback: `get/1` hands back an atom without loading it, and in
    # interactive mode a not-yet-loaded module answers `function_exported?`
    # with false — so the hint silently fell back to nothing.
    if module && Code.ensure_loaded?(module) && function_exported?(module, :description, 0),
      do: module.description()
  end

  defp content_type_label(type) do
    case ContentTypes.get(type) do
      %{label: label} -> label
      _ -> Phoenix.Naming.humanize(type)
    end
  end

  # The labels of the ticked types on which `form`'s machine name is also a
  # built-in `filter[...]` / `sort` name (#2358). On the API such a name always
  # means the built-in (#2292), so the field is reachable only as
  # `custom_filter[<name>]` / `custom_sort=<name>`. Classified by the same
  # function the API's rewrite uses (`CustomFieldAliases`), so the warning and
  # the API cannot disagree. A warning only: the name is still saved.
  defp name_clash(form, scopes, content_types, dynamic_types) do
    case form[:name].value do
      name when is_binary(name) and name != "" ->
        for scope <- scopes,
            {resource, label} <- [scope_resource(scope, content_types, dynamic_types)],
            resource != nil,
            CustomFieldAliases.builtin_filter_name?(resource, name),
            uniq: true,
            do: label

      _ ->
        []
    end
  end

  # The resource a ticked type's API reads run on: every dynamic type shares
  # the entry tier (`KilnCMS.CMS.Entry`).
  defp scope_resource("def:" <> id, _content_types, dynamic_types),
    do: {KilnCMS.CMS.Entry, group_heading({:dynamic, id}, dynamic_types)}

  defp scope_resource(scope, content_types, _dynamic_types) do
    case Enum.find(content_types, &(to_string(&1.type) == scope)) do
      %{resource: resource, label: label} -> {resource, label}
      _ -> {nil, nil}
    end
  end

  attr :id, :string, required: true
  attr :name, :any, default: nil
  attr :types, :list, default: []

  # Non-blocking (#2358): a hard validation would refuse names existing sites
  # already use. Says how the API reaches the field instead.
  defp builtin_name_warning(assigns) do
    ~H"""
    <p
      :if={@types != []}
      id={@id}
      role="status"
      class="-mt-1 flex items-start gap-1.5 text-xs text-warning-ink"
    >
      <.icon name="hero-exclamation-triangle" class="mt-px size-3.5 shrink-0" />
      <span>
        {gettext(
          "“%{name}” is also a built-in field of %{types}. In the API, filter[%{name}] means the built-in one: use custom_filter[%{name}] and custom_sort=%{name} for this field.",
          name: @name,
          types: Enum.join(@types, ", ")
        )}
      </span>
    </p>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  # `{label, name}` pairs: every content type on the site, compiled or dynamic.
  attr :target_types, :list, default: []
  attr :class, :string, default: "sm:col-span-2"

  # Which types a `:reference` field links to: one or several (R2). Ticking
  # one is the plain case; ticking more lets an editor connect records of any
  # of them, each remembering its own type.
  defp target_types_field(assigns) do
    picked = picked_targets(assigns.form)

    errors =
      if used_input?(assigns.form[:target_types]),
        do: assigns.form[:target_type].errors ++ assigns.form[:target_types].errors,
        else: []

    assigns =
      assigns
      |> assign(:picked, picked)
      |> assign(:errors, Enum.map(errors, &translate_error/1))

    ~H"""
    <fieldset
      :if={reference?(@form)}
      id={@id}
      class={@class}
      aria-describedby={"#{@id}-hint"}
    >
      <legend class="mb-1 block text-sm font-medium">{gettext("Links to")}</legend>
      <input type="hidden" name={"#{@form[:target_types].name}[]"} value="" />
      <div class="flex flex-wrap gap-2">
        <label
          :for={{label, name} <- @target_types}
          for={"#{@id}-#{name}"}
          class={[
            "inline-flex cursor-pointer items-center gap-2 rounded-full border px-3 py-1 text-sm transition-colors",
            if(name in @picked,
              do: "border-primary bg-primary/5 text-base-content",
              else: "border-base-content/15 text-base-content/80 hover:border-base-content/30"
            )
          ]}
        >
          <input
            type="checkbox"
            id={"#{@id}-#{name}"}
            name={"#{@form[:target_types].name}[]"}
            value={name}
            checked={name in @picked}
            class="size-3.5 rounded border border-base-content/30 accent-primary"
          />
          {label}
        </label>
      </div>
      <p id={"#{@id}-hint"} class="mt-1 text-xs text-base-content/70">
        {targets_hint(length(@picked))}
      </p>
      <p :for={error <- @errors} class="mt-1 flex items-center gap-1.5 text-sm text-error">
        <.icon name="hero-exclamation-circle" class="size-4" />{error}
      </p>
    </fieldset>
    """
  end

  defp targets_hint(count) when count > 1,
    do:
      gettext(
        "Editors can connect records of any ticked type. Each connection remembers which type it is."
      )

  defp targets_hint(_count),
    do: gettext("Editors choose records of this type. Tick more than one to allow several types.")

  # The type names a form currently links to, from whichever option holds them.
  defp picked_targets(form) do
    FieldDefinition.reference_targets(%{
      target_type: form[:target_type].value,
      target_types: List.wrap(form[:target_types].value) |> Enum.reject(&(&1 in [nil, ""]))
    })
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  # The definition as stored, on the edit form: turning an existing list
  # (a gallery, a list of references) back into a single item is lossy, and
  # the form says so before saving.
  attr :stored, :any, default: nil
  # `{label, name}` pairs, to name a reference's target type in the choices.
  attr :target_types, :list, default: []
  # The labels of the computed fields whose formula reads this one: making the
  # field a list changes what they compute (each item counts, #2682), so the
  # form says so (#2289).
  attr :formula_readers, :list, default: []

  # Single image or a gallery, for a `:media` field — or one row or repeating
  # rows, for a `:group`, or one line or a list, for a `:string`, or one term
  # or several, for a `:select` (which then
  # also asks whether editors may add terms of their own, `allow_custom`), or
  # one value or a list, for a typed scalar (a number, a date, a link, #2289) —
  # with the list's optional item bounds. A `:reference` field asks the same question from
  # both sides in `relationship_counts/1`; this keeps only the warning, shown
  # whenever a stored list is about to become a single item or another type.
  defp multiple_field(assigns) do
    type = list_type(assigns.form)
    multiple? = assigns.form[:multiple].value in [true, "true"]
    stored_type = list_type(assigns.stored)
    target = target_label(assigns.form, assigns.target_types)

    holds? = type in @holds_types

    narrowing = list_change(stored_type, type, holds?, multiple?)

    assigns =
      assigns
      |> assign(:type, type)
      |> assign(:holds?, holds?)
      |> assign(:multiple?, multiple?)
      |> assign(:target, target)
      |> assign(:choices, multiple_choices(type, target))
      # Checkboxes draw only the options (#2284): while they are the chosen
      # input, the open vocabulary is off and says why.
      |> assign(
        :checkboxes?,
        type == :select and multiple? and
          FieldWidgets.resolve(form_widget_subject(assigns.form)) == "checkboxes"
      )
      |> assign(:narrowing, narrowing)
      |> assign(
        :formula_warning?,
        holds? and multiple? and is_nil(stored_type) and assigns.formula_readers != []
      )

    # The warning outlives the toggle: retyping a list field to another type
    # narrows it just the same (`SyncFieldValues`), so it shows then too.
    ~H"""
    <div :if={@type == :flexible} class="sm:col-span-2">
      <.item_bounds_fieldset form={@form} id={"#{@id}-bounds"} />
      <p id={"#{@id}-item-types-hint"} class="mt-2 text-xs text-base-content/70">
        {gettext(
          "Once the field is saved, add the kinds of item it can hold — a hero, a quote — under it in the list below. Each kind has its own fields and settings."
        )}
      </p>
    </div>
    <div :if={@holds? || @narrowing} class="sm:col-span-2">
      <fieldset :if={@holds?}>
        <legend class="mb-1 block text-sm font-medium">{gettext("Holds")}</legend>
        <div class="grid gap-2 sm:grid-cols-2">
          <label
            :for={{value, title, hint, icon} <- @choices}
            for={"#{@id}-#{value}"}
            class={[
              "flex cursor-pointer items-start gap-3 rounded-lg border p-3 transition-colors",
              if(to_string(@multiple?) == value,
                do: "border-primary bg-primary/5",
                else: "border-base-content/15 hover:border-base-content/30"
              )
            ]}
          >
            <input
              type="radio"
              id={"#{@id}-#{value}"}
              name={@form[:multiple].name}
              value={value}
              checked={to_string(@multiple?) == value}
              class="mt-0.5 size-4 accent-primary"
            />
            <span class="min-w-0">
              <span class="flex items-center gap-1.5 text-sm font-medium">
                <.icon name={icon} class="size-4 text-base-content/60" />
                {title}
              </span>
              <span class="mt-0.5 block text-xs text-base-content/70">{hint}</span>
            </span>
          </label>
        </div>
        <fieldset
          :if={@multiple?}
          id={"#{@id}-bounds"}
          class="mt-3 rounded-lg border border-base-content/10 bg-base-200/40 p-3"
        >
          <legend class="px-1 text-sm font-medium">
            {bounds_legend(@type, @target)}
            <span class="font-normal text-base-content/70">{gettext("(optional)")}</span>
          </legend>
          <div class="grid gap-3 sm:grid-cols-2">
            <.input
              field={@form[:min_items]}
              type="number"
              min="0"
              step="1"
              inputmode="numeric"
              label={gettext("Minimum")}
              placeholder={gettext("No minimum")}
            />
            <.input
              field={@form[:max_items]}
              type="number"
              min="1"
              step="1"
              inputmode="numeric"
              label={gettext("Maximum")}
              placeholder={gettext("No limit")}
            />
          </div>
          <p class="mt-2 text-xs text-base-content/70">
            {gettext(
              "Leave a box empty for no limit. Editors are told when they save outside these numbers; an empty field is fine unless Required is ticked."
            )}
          </p>
        </fieldset>
        <label
          :if={@type == :select and @multiple?}
          for={"#{@id}-allow-custom"}
          class="mt-3 flex items-start gap-2 text-sm"
        >
          <input type="hidden" name={@form[:allow_custom].name} value="false" />
          <input
            type="checkbox"
            id={"#{@id}-allow-custom"}
            name={@form[:allow_custom].name}
            value="true"
            checked={@form[:allow_custom].value in [true, "true"] and not @checkboxes?}
            disabled={@checkboxes?}
            aria-describedby={if @checkboxes?, do: "#{@id}-allow-custom-conflict"}
            class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary disabled:cursor-not-allowed disabled:opacity-60"
          />
          <span>
            {gettext("Editors can add new terms")}
            <span class="block text-xs text-base-content/70">
              {gettext(
                "For a vocabulary that grows, like properties or keywords. The options become suggestions, and terms already used on this type are suggested too. A new term does not join the options."
              )}
            </span>
            <span
              :if={@checkboxes?}
              id={"#{@id}-allow-custom-conflict"}
              class="mt-0.5 block text-xs text-base-content/70"
            >
              {gettext(
                "Checkboxes show only the options. Pick Tags as the editor input to allow new terms."
              )}
            </span>
          </span>
        </label>
        <p
          :if={@type == :group}
          id={"#{@id}-sub-fields-hint"}
          class="mt-2 text-xs text-base-content/70"
        >
          {gettext(
            "Once the field is saved, add the fields each row holds — an amount, a unit — under it in the list below."
          )}
        </p>
      </fieldset>
      <p
        :if={@narrowing}
        id={"#{@id}-narrowing"}
        role="status"
        class="mt-2 flex items-start gap-1.5 text-xs text-warning-ink"
      >
        <.icon name="hero-exclamation-triangle" class="mt-px size-3.5 shrink-0" />
        {narrowing_warning(@narrowing)}
      </p>
      <p
        :if={@formula_warning?}
        id={"#{@id}-formulas"}
        role="status"
        class="mt-2 flex items-start gap-1.5 text-xs text-base-content/70"
      >
        <.icon name="hero-information-circle" class="mt-px size-3.5 shrink-0" />
        {gettext(
          "Read by a formula in %{fields}. Once this field holds a list, sum, min and max use every item and text joins them with commas. Stored values are recomputed on each record's next save.",
          fields: Enum.join(@formula_readers, ", ")
        )}
      </p>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true

  # How many items a flexible field holds, as the admin's min/max (#2282).
  defp item_bounds_fieldset(assigns) do
    ~H"""
    <fieldset
      id={@id}
      class="rounded-lg border border-base-content/10 bg-base-200/40 p-3"
    >
      <legend class="px-1 text-sm font-medium">
        {gettext("How many items")}
        <span class="font-normal text-base-content/70">{gettext("(optional)")}</span>
      </legend>
      <div class="grid gap-3 sm:grid-cols-2">
        <.input
          field={@form[:min_items]}
          type="number"
          min="0"
          step="1"
          inputmode="numeric"
          label={gettext("Minimum")}
          placeholder={gettext("No minimum")}
        />
        <.input
          field={@form[:max_items]}
          type="number"
          min="1"
          step="1"
          inputmode="numeric"
          label={gettext("Maximum")}
          placeholder={gettext("No limit")}
        />
      </div>
      <p class="mt-2 text-xs text-base-content/70">
        {gettext(
          "Leave a box empty for no limit. A field with no maximum is still capped, at 100 items unless the site is configured otherwise."
        )}
      </p>
    </fieldset>
    """
  end

  # A list of phrases or a typed list (#2289) — what the field list badges
  # "list"; a multiple select is badged by its own words.
  defp scalar_list?(type), do: type == :string or type in @typed_list_types

  # The labels of the computed fields among `definitions` whose formula reads
  # `definition` (`Computed.references/1`).
  defp formula_readers(definitions, definition) do
    for %{field_type: :computed} = reader <- definitions,
        reader.id != definition.id,
        definition.name in Computed.references(reader.compute),
        do: reader.label
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  # `{label, name}` pairs, to name a reference's target type in the wording.
  attr :target_types, :list, default: []

  # What deleting a target for good does to the records connected to it
  # (R5), asked from the target's side. How many records may connect to one
  # target (R1b) is asked with the other counts, in `relationship_counts/1`.
  defp target_rules_field(assigns) do
    assigns =
      assigns
      |> assign(:reference?, reference?(assigns.form))
      |> assign(:target, target_label(assigns.form, assigns.target_types))
      |> assign(:rule, to_string(assigns.form[:on_target_delete].value || "keep"))

    ~H"""
    <div :if={@reference?} id={@id} class="sm:col-span-2">
      <fieldset>
        <legend class="mb-1 block text-sm font-medium">{delete_legend(@target)}</legend>
        <div class="grid gap-2 sm:grid-cols-3">
          <label
            :for={{value, title, hint, icon} <- delete_choices()}
            for={"#{@id}-delete-#{value}"}
            class={[
              "flex cursor-pointer items-start gap-3 rounded-lg border p-3 transition-colors",
              if(@rule == value,
                do: "border-primary bg-primary/5",
                else: "border-base-content/15 hover:border-base-content/30"
              )
            ]}
          >
            <input
              type="radio"
              id={"#{@id}-delete-#{value}"}
              name={@form[:on_target_delete].name}
              value={value}
              checked={@rule == value}
              class="mt-0.5 size-4 accent-primary"
            />
            <span class="min-w-0">
              <span class="flex items-center gap-1.5 text-sm font-medium">
                <.icon name={icon} class="size-4 text-base-content/60" />
                {title}
              </span>
              <span class="mt-0.5 block text-xs text-base-content/70">{hint}</span>
            </span>
          </label>
        </div>
        <.newer_setting_note
          field={@form[:on_target_delete]}
          id={"#{@id}-delete-newer"}
          acts_as={gettext("Until you choose one of these, nothing linked can be deleted for good.")}
        />
        <p class="mt-1 text-xs text-base-content/70">
          {gettext(
            "Moving a record to the trash never changes anything here — restoring it brings everything back. These only apply when it is deleted for good."
          )}
        </p>
      </fieldset>
    </div>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :id, :string, required: true
  attr :acts_as, :string, required: true, doc: "what the value does here, as a sentence"

  # Beside a set of radios, none of which is the stored value because a newer
  # release wrote it (#3890).
  defp newer_setting_note(assigns) do
    ~H"""
    <p
      :if={match?(%UnknownAtom{}, @field.value)}
      id={@id}
      class="mt-2 flex items-start gap-1.5 text-xs text-base-content/70"
    >
      <.icon name="hero-information-circle" class="mt-px size-4 shrink-0" />
      <span>
        {gettext("Set to “%{value}” by a newer version of Kiln.", value: @field.value)} {@acts_as}
      </span>
    </p>
    """
  end

  # A select's options, with the stored value first when a newer release wrote
  # it (#3890): without one to match, the browser would pick the first option
  # and the next save would store it.
  defp with_newer_option(options, %{value: %UnknownAtom{value: value}}),
    do: [{gettext("%{value} (from a newer version)", value: value), value} | options]

  defp with_newer_option(options, _field), do: options

  defp delete_legend(target) when is_binary(target),
    do: gettext("When a linked %{type} is deleted for good…", type: target)

  defp delete_legend(_target), do: gettext("When a linked record is deleted for good…")

  defp delete_choices do
    [
      {"keep", gettext("Leave the link"),
       gettext("Records keep pointing at it and show it as missing until someone edits them."),
       "hero-link"},
      {"clear", gettext("Remove it from them"),
       gettext(
         "It is taken out of every record that links to it, and published ones are updated."
       ), "hero-scissors"},
      {"restrict", gettext("Don't allow it"),
       gettext(
         "It can go to the trash, but can't be deleted for good while anything still links to it."
       ), "hero-lock-closed"}
    ]
  end

  # A repeating group's row bounds in the list, when it has any.
  defp rows_summary(%{min_items: min, max_items: max}) do
    case {min, max} do
      {nil, nil} -> gettext("Any number of rows.")
      {min, nil} -> ngettext("At least one row.", "At least %{count} rows.", min)
      {nil, max} -> ngettext("At most one row.", "At most %{count} rows.", max)
      {same, same} -> ngettext("Exactly one row.", "Exactly %{count} rows.", same)
      {min, max} -> gettext("Between %{min} and %{max} rows.", min: min, max: max)
    end
  end

  # A flexible field's item bounds in the list, when it has any (#2282).
  defp items_summary(%{min_items: min, max_items: max}) do
    case {min, max} do
      {nil, nil} -> gettext("Any number of items.")
      {min, nil} -> ngettext("At least one item.", "At least %{count} items.", min)
      {nil, max} -> ngettext("At most one item.", "At most %{count} items.", max)
      {same, same} -> ngettext("Exactly one item.", "Exactly %{count} items.", same)
      {min, max} -> gettext("Between %{min} and %{max} items.", min: min, max: max)
    end
  end

  # A field's value constraints in the list (#2276), when it has any.
  defp constraints_summary(%{validation: validation} = definition) do
    validation = FieldConstraints.normalize(validation)

    [
      range_summary(validation["min"], validation["max"]),
      number_options_summary(definition),
      length_summary(validation["min_length"], validation["max_length"]),
      if(validation["pattern"], do: gettext("Must match a pattern.")),
      palette_summary(validation["palette"]),
      if(is_map(validation["json_schema"]), do: gettext("Checked against a JSON Schema.")),
      if(validation["unique"] == true, do: gettext("Each value used once."))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp palette_summary(colors) when is_list(colors) and colors != [],
    do:
      ngettext(
        "Limited to %{count} color.",
        "Limited to %{count} colors.",
        length(colors)
      )

  defp palette_summary(_none), do: nil

  # A number's step, prefix and suffix (#2432), in the list.
  defp number_options_summary(definition) do
    step = Map.get(definition, :step)
    prefix = Map.get(definition, :prefix)
    suffix = Map.get(definition, :suffix)

    parts =
      [
        if(is_number(step),
          do:
            gettext("In steps of %{step}.",
              step: if(step == trunc(step), do: trunc(step), else: step)
            )
        ),
        if(prefix not in [nil, ""], do: gettext("Prefix %{prefix}.", prefix: prefix)),
        if(suffix not in [nil, ""], do: gettext("Suffix %{suffix}.", suffix: suffix))
      ]
      |> Enum.reject(&is_nil/1)

    if parts != [], do: Enum.join(parts, " ")
  end

  defp range_summary(nil, nil), do: nil
  defp range_summary(min, nil), do: gettext("At least %{min}.", min: min)
  defp range_summary(nil, max), do: gettext("At most %{max}.", max: max)
  defp range_summary(min, max), do: gettext("From %{min} to %{max}.", min: min, max: max)

  defp length_summary(nil, nil), do: nil

  defp length_summary(min, nil),
    do: ngettext("At least %{count} character.", "At least %{count} characters.", min)

  defp length_summary(nil, max),
    do: ngettext("At most %{count} character.", "At most %{count} characters.", max)

  defp length_summary(min, max),
    do: gettext("%{min} to %{max} characters.", min: min, max: max)

  # The structured-data meaning in the list (#2044), when it has one.
  defp schema_org_summary(%{schema_org_property: :author}),
    do: gettext("Named as the page's authors in its structured data.")

  defp schema_org_summary(%{schema_org_property: :contributor}),
    do: gettext("Named as the page's contributors in its structured data.")

  defp schema_org_summary(_definition), do: ""

  # The delete rule in the list, after the summary, when it is not the
  # default.
  defp target_rules_summary(definition, target_types) do
    target =
      definition
      |> FieldDefinition.reference_targets()
      |> Enum.map(&type_label_for(target_types, &1))
      |> types_phrase() || gettext("record")

    case FieldDefinition.target_delete_of(definition) do
      :clear ->
        gettext(
          "%{type} records deleted for good are removed from the records linking to them.",
          type: target
        )

      :restrict ->
        gettext("%{type} records can't be deleted for good while anything links to them.",
          type: target
        )

      _keep ->
        ""
    end
  end

  # One plain line under a reference field in the list: the relationship read
  # from both sides, so an admin can scan the fields without opening each one.
  defp reference_summary(definition, target_types, dynamic_types) do
    relationship_sentence(%{
      source: group_heading(scope_key(definition), dynamic_types),
      target:
        definition
        |> FieldDefinition.reference_targets()
        |> Enum.map(&type_label_for(target_types, &1))
        |> types_phrase(),
      multiple?: definition.multiple,
      min: definition.min_items,
      max: definition.max_items,
      max_sources: definition.max_sources,
      inverse: definition.inverse_label
    })
  end

  # The same sentence for a form being filled in, so the admin reads what
  # they are about to save.
  defp form_sentence(form, source, target_types) do
    relationship_sentence(%{
      source: source,
      target: target_label(form, target_types),
      multiple?: form[:multiple].value in [true, "true"],
      min: count_value(form[:min_items].value),
      max: count_value(form[:max_items].value),
      max_sources: count_value(form[:max_sources].value),
      inverse: form[:inverse_label].value
    })
  end

  # "Each Recipe connects several Ingredient records (up to 5); each
  # Ingredient can be linked from at most 2 Recipe records." — the stored
  # options (`multiple`, `min_items`/`max_items`, `max_sources`,
  # `inverse_label`) in the words of Toolset's relationship wizard.
  defp relationship_sentence(%{} = parts) do
    source = parts.source || gettext("record")
    target = parts.target || gettext("linked record")

    this_side =
      if parts.multiple?,
        do:
          gettext("Each %{source} connects several %{type} records (%{count})",
            source: source,
            type: target,
            count: item_bounds_label(parts.min, parts.max)
          ),
        else: gettext("Each %{source} connects one %{type}", source: source, type: target)

    other_side =
      case parts.max_sources do
        nil ->
          gettext("each %{type} can be linked from any number of %{source} records",
            source: source,
            type: target
          )

        count ->
          ngettext(
            "each %{type} can be linked from only one %{source}",
            "each %{type} can be linked from at most %{count} %{source} records",
            count,
            source: source,
            type: target
          )
      end

    sentence =
      gettext("%{this_side}; %{other_side}.", this_side: this_side, other_side: other_side)

    case parts.inverse do
      label when is_binary(label) and label != "" ->
        gettext("%{sentence} Each %{type} lists them as “%{label}”.",
          sentence: sentence,
          type: target,
          label: label
        )

      _none ->
        sentence
    end
  end

  defp count_value(value) when is_integer(value), do: value

  defp count_value(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {count, ""} when count >= 0 -> count
      _other -> nil
    end
  end

  defp count_value(_value), do: nil

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :inverse_id, :string, required: true
  attr :target_types, :list, default: []
  attr :source, :string, default: nil
  # The add form fills the machine name from the label; the edit form keeps it.
  attr :name?, :boolean, default: false
  # The ticked types the machine name shadows a built-in of (`name_clash/4`).
  attr :name_clash, :list, default: []

  # Step 3 of a relationship: what each side calls it. This side's label is
  # the field's; the other side's is the reverse list (R4).
  defp relationship_names(assigns) do
    ~H"""
    <section id={@id} aria-labelledby={"#{@id}-heading"} class="space-y-3 sm:col-span-2">
      <.step_heading number={3} id={"#{@id}-heading"}>
        {gettext("What each side calls it")}
      </.step_heading>
      <div class="grid items-start gap-3 lg:grid-cols-2">
        <fieldset class="rounded-lg border border-base-content/10 bg-base-200/40 p-3">
          <legend class="px-1 text-sm font-medium">
            {gettext("What %{type} calls this", type: @source || gettext("the record"))}
          </legend>
          <div class="grid gap-3">
            <.input
              field={@form[:label]}
              label={gettext("Label")}
              placeholder={gettext("Ingredients")}
            />
            <.input
              :if={@name?}
              field={@form[:name]}
              label={gettext("Machine name")}
              placeholder="ingredients"
              hint={gettext("Filled in from the label until you change it.")}
            />
            <.builtin_name_warning
              :if={@name?}
              id={"#{@id}-builtin"}
              name={@form[:name].value}
              types={@name_clash}
            />
          </div>
        </fieldset>
        <.inverse_field form={@form} id={@inverse_id} target_types={@target_types} />
      </div>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :source, :string, default: nil
  attr :target_types, :list, default: []

  # What the admin is about to save, as the field list will say it.
  defp relationship_summary(assigns) do
    ~H"""
    <p
      :if={reference?(@form)}
      id={@id}
      role="status"
      class="rounded-lg bg-base-200/60 p-3 text-sm sm:col-span-2"
    >
      <span class="font-medium">{gettext("In one sentence:")}</span>
      {form_sentence(@form, @source, @target_types)}
    </p>
    """
  end

  # The add form's source side as words: the ticked types, "Recipe or Post".
  defp scopes_label(scopes, content_types, dynamic_types) do
    labels =
      Enum.flat_map(scopes, fn
        "def:" <> id ->
          for dt <- dynamic_types, dt.definition.id == id, do: dt.label

        type ->
          for ct <- content_types, to_string(ct.type) == type, do: ct.label
      end)

    types_phrase(labels)
  end

  # The value form's type picker: every type but `:reference`, which is
  # "A relationship" now.
  defp value_type_options(field_types),
    do: for(type <- field_types, type != :reference, do: {type_label(type), type})

  # The step heading over the delete rule, in the relationship form.
  attr :id, :string, required: true
  attr :form, :any, required: true
  attr :target_types, :list, default: []
  attr :catalog, :map, required: true

  defp relationship_rules(assigns) do
    ~H"""
    <section aria-labelledby={"#{@id}-heading"} class="space-y-3 sm:col-span-2">
      <.step_heading number={4} id={"#{@id}-heading"}>
        {gettext("When one is deleted")}
      </.step_heading>
      <.target_rules_field form={@form} id={@id} target_types={@target_types} />
    </section>
    <section aria-labelledby={"#{@id}-meaning-heading"} class="space-y-3 sm:col-span-2">
      <.step_heading number={5} id={"#{@id}-meaning-heading"}>
        {gettext("What they are to the page")}
      </.step_heading>
      <.input
        field={@form[:schema_org_property]}
        id={"#{@id}-schema-org-property"}
        type="select"
        label={gettext("For search engines, the linked records are")}
        prompt={gettext("Nothing in particular")}
        options={with_newer_option(schema_org_property_options(), @form[:schema_org_property])}
        hint={
          gettext(
            "Pick Authors for a byline: each linked record is then named as an author of the page in its structured data, and in the By line on the site's own pages."
          )
        }
      />
    </section>
    <KilnCMSWeb.FieldSelectionComponents.selection_step
      id={"#{@id}-selection"}
      form={@form}
      targets={picked_targets(@form)}
      catalog={@catalog}
    />
    <section aria-labelledby={"#{@id}-inline-heading"} class="space-y-3 sm:col-span-2">
      <.step_heading number={7} id={"#{@id}-inline-heading"}>
        {gettext("Editing the linked records")}
      </.step_heading>
      <label for={"#{@id}-edit-inline"} class="flex cursor-pointer items-start gap-3 text-sm">
        <input type="hidden" name={@form[:edit_inline].name} value="false" />
        <input
          type="checkbox"
          id={"#{@id}-edit-inline"}
          name={@form[:edit_inline].name}
          value="true"
          checked={@form[:edit_inline].value in [true, "true"]}
          aria-describedby={"#{@id}-edit-inline-hint"}
          class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary"
        />
        <span>
          <span class="font-medium">{gettext("Let editors edit the related record here")}</span>
          <span id={"#{@id}-edit-inline-hint"} class="mt-0.5 block text-xs text-base-content/70">
            {gettext(
              "Each linked record gets an expandable card in the editor. A related record is saved on its own, under its own permissions, not with this page, and only editors who may change it see a card."
            )}
          </span>
        </span>
      </label>
    </section>
    """
  end

  # The schema.org meaning of a reference's targets (#2044), as the select
  # offers it.
  defp schema_org_property_options do
    [{gettext("Authors"), "author"}, {gettext("Contributors"), "contributor"}]
  end

  attr :form, :any, required: true
  attr :id, :string, required: true

  # The first question on both forms (R9): a value, or a connection to other
  # records. Toolset's relationship wizard starts the same way, so an admin
  # who means "recipes have ingredients" never has to know that is a
  # reference field.
  defp kind_field(assigns) do
    assigns =
      assign(assigns, :kind, if(reference?(assigns.form), do: "relationship", else: "value"))

    ~H"""
    <fieldset id={@id} class="sm:col-span-2">
      <legend class="mb-1 block text-sm font-medium">{gettext("This field holds")}</legend>
      <div class="grid gap-2 sm:grid-cols-2">
        <label
          :for={{value, title, hint, icon} <- kind_choices()}
          for={"#{@id}-#{value}"}
          class={[
            "flex cursor-pointer items-start gap-3 rounded-lg border p-3 transition-colors",
            if(@kind == value,
              do: "border-primary bg-primary/5",
              else: "border-base-content/15 hover:border-base-content/30"
            )
          ]}
        >
          <input
            type="radio"
            id={"#{@id}-#{value}"}
            name={"#{@form.name}[kind]"}
            value={value}
            checked={@kind == value}
            class="mt-0.5 size-4 accent-primary"
          />
          <span class="min-w-0">
            <span class="flex items-center gap-1.5 text-sm font-medium">
              <.icon name={icon} class="size-4 text-base-content/60" />
              {title}
            </span>
            <span class="mt-0.5 block text-xs text-base-content/70">{hint}</span>
          </span>
        </label>
      </div>
    </fieldset>
    """
  end

  defp kind_choices do
    [
      {"value", gettext("A value"),
       gettext("Text, a number, a date, an image — typed or picked on each record."),
       "hero-pencil-square"},
      {"relationship", gettext("A relationship"),
       gettext(
         "Connects each record to records of another type — a recipe's ingredients, a post's author."
       ), "hero-arrows-right-left"}
    ]
  end

  attr :number, :integer, required: true
  attr :id, :string, required: true
  slot :inner_block, required: true

  defp step_heading(assigns) do
    ~H"""
    <h3 id={@id} class="flex items-center gap-2 text-sm font-semibold">
      <span
        aria-hidden="true"
        class="inline-flex size-5 shrink-0 items-center justify-center rounded-full bg-primary/15 text-xs font-semibold text-primary-ink"
      >
        {@number}
      </span>
      {render_slot(@inner_block)}
    </h3>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :target_types, :list, default: []
  # The add form picks the source types (`scopes`, the same checkboxes the
  # value form shows as "Content types"); the edit form names its one type.
  attr :content_types, :list, default: []
  attr :dynamic_types, :list, default: []
  attr :scopes, :list, default: nil
  attr :scope_error, :string, default: nil
  attr :source, :string, default: nil
  attr :targets_id, :string, required: true

  # Step 1 of a relationship: both sides, named as a sentence — "Recipe links
  # to Ingredient" — with as many target types as the admin ticks (R2).
  defp relationship_sides(assigns) do
    assigns = assign(assigns, :target, target_label(assigns.form, assigns.target_types))

    ~H"""
    <section id={@id} aria-labelledby={"#{@id}-heading"} class="space-y-3 sm:col-span-2">
      <.step_heading number={1} id={"#{@id}-heading"}>
        {gettext("Which records connect")}
      </.step_heading>
      <div class="grid items-start gap-3 rounded-lg border border-base-content/10 p-3 sm:grid-cols-[1fr_auto_1fr]">
        <fieldset id={"#{@id}-source"}>
          <legend class="mb-1 block text-sm font-medium">{gettext("From")}</legend>
          <div :if={@scopes} class="flex flex-wrap gap-2">
            <input type="hidden" name="field_definition[scopes][]" value="" />
            <.scope_checkbox
              :for={ct <- @content_types}
              value={to_string(ct.type)}
              label={ct.label}
              scopes={@scopes}
              chip
            />
            <.scope_checkbox
              :for={dt <- @dynamic_types}
              value={"def:#{dt.definition.id}"}
              label={dt.label}
              scopes={@scopes}
              chip
            />
          </div>
          <p :if={!@scopes} class="text-sm">
            <span class="inline-flex items-center rounded-full border border-primary bg-primary/5 px-3 py-1">
              {@source}
            </span>
          </p>
          <p :if={@scopes} class="mt-1 text-xs text-base-content/70">
            {gettext("The records this field is on. Each ticked type gets its own copy.")}
          </p>
          <p :if={@scope_error} class="mt-1.5 flex items-center gap-2 text-sm text-error">
            <.icon name="hero-exclamation-circle" class="size-5" />
            {@scope_error}
          </p>
        </fieldset>
        <.icon
          name="hero-arrow-right"
          class="mx-auto hidden size-5 self-center text-base-content/40 sm:block"
        />
        <.target_types_field
          form={@form}
          id={@targets_id}
          target_types={@target_types}
          class=""
        />
      </div>
      <p id={"#{@id}-sentence"} class="text-sm text-base-content/80">
        <%= if @source && @target do %>
          {gettext("%{source} links to %{type}.", source: @source, type: @target)}
        <% else %>
          {gettext("Tick a type on each side.")}
        <% end %>
      </p>
    </section>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  # Ids kept from the 1.5 form, so its radios and the bounds keep them.
  attr :multiple_id, :string, required: true
  attr :target_types, :list, default: []
  attr :source, :string, default: nil

  # Step 2 of a relationship: how many on each side, Toolset-style. This side
  # is `multiple` with its optional item bounds; the other side is
  # `max_sources` (R1b), as any number, only one, or a typed limit.
  defp relationship_counts(assigns) do
    target = target_label(assigns.form, assigns.target_types)
    multiple? = assigns.form[:multiple].value in [true, "true"]

    assigns =
      assigns
      |> assign(:target, target)
      |> assign(:multiple?, multiple?)
      |> assign(:choices, multiple_choices(:reference, target))
      |> assign(:limit, sources_limit(assigns.form))
      |> assign(:limit_choices, sources_choices(assigns.source))

    ~H"""
    <section id={@id} aria-labelledby={"#{@id}-heading"} class="space-y-3 sm:col-span-2">
      <.step_heading number={2} id={"#{@id}-heading"}>
        {gettext("How many on each side")}
      </.step_heading>
      <div class="grid gap-3 lg:grid-cols-2">
        <fieldset class="rounded-lg border border-base-content/10 p-3">
          <legend class="px-1 text-sm font-medium">
            {gettext("Each %{source} connects…", source: @source || gettext("record"))}
          </legend>
          <div class="grid gap-2">
            <label
              :for={{value, title, hint, icon} <- @choices}
              for={"#{@multiple_id}-#{value}"}
              class={[
                "flex cursor-pointer items-start gap-3 rounded-lg border p-3 transition-colors",
                if(to_string(@multiple?) == value,
                  do: "border-primary bg-primary/5",
                  else: "border-base-content/15 hover:border-base-content/30"
                )
              ]}
            >
              <input
                type="radio"
                id={"#{@multiple_id}-#{value}"}
                name={@form[:multiple].name}
                value={value}
                checked={to_string(@multiple?) == value}
                class="mt-0.5 size-4 accent-primary"
              />
              <span class="min-w-0">
                <span class="flex items-center gap-1.5 text-sm font-medium">
                  <.icon name={icon} class="size-4 text-base-content/60" />
                  {title}
                </span>
                <span class="mt-0.5 block text-xs text-base-content/70">{hint}</span>
              </span>
            </label>
          </div>
          <fieldset
            :if={@multiple?}
            id={"#{@multiple_id}-bounds"}
            class="mt-3 rounded-lg border border-base-content/10 bg-base-200/40 p-3"
          >
            <legend class="px-1 text-sm font-medium">
              {bounds_legend(:reference, @target)}
              <span class="font-normal text-base-content/70">{gettext("(optional)")}</span>
            </legend>
            <div class="grid gap-3 sm:grid-cols-2">
              <.input
                field={@form[:min_items]}
                type="number"
                min="0"
                step="1"
                inputmode="numeric"
                label={gettext("Minimum")}
                placeholder={gettext("No minimum")}
              />
              <.input
                field={@form[:max_items]}
                type="number"
                min="1"
                step="1"
                inputmode="numeric"
                label={gettext("Maximum")}
                placeholder={gettext("No limit")}
              />
            </div>
            <p class="mt-2 text-xs text-base-content/70">
              {gettext(
                "Leave a box empty for no limit. Editors are told when they save outside these numbers; an empty field is fine unless Required is ticked."
              )}
            </p>
          </fieldset>
        </fieldset>

        <fieldset class="rounded-lg border border-base-content/10 p-3">
          <legend class="px-1 text-sm font-medium">
            {gettext("Each %{type} can be linked from…", type: @target || gettext("linked record"))}
          </legend>
          <div class="grid gap-2">
            <label
              :for={{value, title, hint, icon} <- @limit_choices}
              for={"#{@id}-sources-#{value}"}
              class={[
                "flex cursor-pointer items-start gap-3 rounded-lg border p-3 transition-colors",
                if(@limit == value,
                  do: "border-primary bg-primary/5",
                  else: "border-base-content/15 hover:border-base-content/30"
                )
              ]}
            >
              <input
                type="radio"
                id={"#{@id}-sources-#{value}"}
                name={"#{@form.name}[sources_limit]"}
                value={value}
                checked={@limit == value}
                class="mt-0.5 size-4 accent-primary"
              />
              <span class="min-w-0">
                <span class="flex items-center gap-1.5 text-sm font-medium">
                  <.icon name={icon} class="size-4 text-base-content/60" />
                  {title}
                </span>
                <span class="mt-0.5 block text-xs text-base-content/70">{hint}</span>
              </span>
            </label>
          </div>
          <div :if={@limit == "some"} id={"#{@id}-sources-limit"} class="mt-3 max-w-xs">
            <.input
              field={@form[:max_sources]}
              type="number"
              min="1"
              step="1"
              inputmode="numeric"
              label={gettext("At most")}
              placeholder={gettext("No limit")}
            />
          </div>
          <p class="mt-2 text-xs text-base-content/70">
            {gettext(
              "Limit it when what you link to is scarce — a seat, a slot, a featured place. Once a record is full, editors see it as full in the picker. Lowering the number later never removes links that already exist."
            )}
          </p>
        </fieldset>
      </div>
    </section>
    """
  end

  # Which of the three choices the form is on: the one last picked, else the
  # one the stored `max_sources` reads as.
  defp sources_limit(form) do
    case form.params["sources_limit"] do
      limit when limit in ["any", "one", "some"] ->
        limit

      _unpicked ->
        case count_value(form[:max_sources].value) do
          nil -> "any"
          1 -> "one"
          _count -> "some"
        end
    end
  end

  defp sources_choices(source) do
    source = source || gettext("record")

    [
      {"any", gettext("Any number of %{source} records", source: source),
       gettext("Many-to-many: an ingredient goes in every recipe that uses it."),
       "hero-squares-plus"},
      {"one", gettext("Only one %{source}", source: source),
       gettext("One-to-many: a chapter belongs to a single book."), "hero-link"},
      {"some", gettext("A limited number"),
       gettext("At most the number you set — three speakers per panel."), "hero-hashtag"}
    ]
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :target_types, :list, default: []

  # The other side of a reference (R4), in the voice of the rest of the
  # form: what the linked-to record calls the records that link to it. Its
  # machine name fills in from the label unless an admin changes it.
  defp inverse_field(assigns) do
    assigns =
      assign(
        assigns,
        :target,
        target_label(assigns.form, assigns.target_types) || gettext("the linked record")
      )

    ~H"""
    <fieldset
      :if={reference?(@form)}
      id={@id}
      class="rounded-lg border border-base-content/10 bg-base-200/40 p-3"
    >
      <legend class="px-1 text-sm font-medium">
        {gettext("What %{type} calls this", type: @target)}
        <span class="font-normal text-base-content/70">{gettext("(optional)")}</span>
      </legend>
      <div class="grid gap-3">
        <.input
          field={@form[:inverse_label]}
          label={gettext("Name on the other side")}
          placeholder={gettext("Recipes using this ingredient")}
        />
        <.input
          field={@form[:inverse_name]}
          label={gettext("Machine name")}
          placeholder="used_in_recipes"
          hint={gettext("Filled in from the name if left empty. The API uses it.")}
        />
      </div>
      <p class="mt-2 text-xs text-base-content/70">
        {gettext(
          "Give it a name and every %{type} shows a list of the records that connect to it through this field. Leave it empty for no list.",
          type: @target
        )}
      </p>
    </fieldset>
    """
  end

  defp item_bounds_label(nil, nil), do: gettext("any number")
  defp item_bounds_label(min, nil), do: gettext("at least %{min}", min: min)
  defp item_bounds_label(nil, max), do: gettext("up to %{max}", max: max)
  defp item_bounds_label(same, same), do: gettext("exactly %{count}", count: same)
  defp item_bounds_label(min, max), do: gettext("%{min} to %{max}", min: min, max: max)

  # The stored list (`stored_type`, nil when the stored field holds no list) that
  # the form as it now stands would cut to its first item, or nil. Retyped into
  # another type that is still a list, every item converts.
  defp list_change(stored, stored, _holds?, true), do: nil
  defp list_change(_stored, _type, true, true), do: nil
  defp list_change(stored, _type, _holds?, _multiple?), do: stored

  # The list-capable type a form or a stored definition is, or nil. A stored
  # held list (#2680: its type no longer takes lists) is `{:held, type}`, so
  # any save of it narrows, with its own warning.
  defp list_type(nil), do: nil

  defp list_type(%Phoenix.HTML.Form{} = form),
    do: Map.get(@list_type_names, to_string(form[:field_type].value))

  defp list_type(%{field_type: type, multiple: true} = stored) do
    cond do
      type in ClearMultiple.list_types() -> type
      FieldDefinition.held_list?(stored) -> {:held, type}
      true -> nil
    end
  end

  defp list_type(_stored), do: nil

  # The reference's target types as an admin reads them ("Page", "Page or
  # Post"), once picked.
  defp target_label(form, target_types) do
    case picked_targets(form) do
      [] -> nil
      names -> names |> Enum.map(&type_label_for(target_types, &1)) |> types_phrase()
    end
  end

  defp types_phrase([]), do: nil
  defp types_phrase([only]), do: only

  defp types_phrase(labels) do
    {init, [last]} = Enum.split(labels, -1)
    gettext("%{types} or %{last}", types: Enum.join(init, ", "), last: last)
  end

  defp type_label_for(target_types, name) do
    case List.keyfind(target_types, name, 1) do
      {label, _name} -> label
      nil -> name
    end
  end

  defp bounds_legend(:reference, target) when is_binary(target),
    do: gettext("How many %{type} records can be connected", type: target)

  defp bounds_legend(:media, _target), do: gettext("How many images")
  defp bounds_legend(:group, _target), do: gettext("How many rows")
  defp bounds_legend(:select, _target), do: gettext("How many terms")
  defp bounds_legend(:string, _target), do: gettext("How many items")
  defp bounds_legend(:user, _target), do: gettext("How many people")
  defp bounds_legend(_type, _target), do: gettext("How many items")

  defp multiple_choices(:media, _target) do
    [
      {"false", gettext("A single item"), gettext("One image — a hero, a logo, a portrait."),
       "hero-photo"},
      {"true", gettext("A gallery"),
       gettext("Several images, in the order the editor arranges them."), "hero-squares-2x2"}
    ]
  end

  defp multiple_choices(:group, _target) do
    [
      {"false", gettext("One set of values"),
       gettext("A single row — a product's specifications, a venue's address."),
       "hero-rectangle-group"},
      {"true", gettext("Repeating rows"),
       gettext(
         "As many rows as the editor adds, in the order they arrange them — dosages, steps."
       ), "hero-table-cells"}
    ]
  end

  defp multiple_choices(:string, _target) do
    [
      {"false", gettext("One line"), gettext("A single short text — a name, a code."),
       "hero-minus"},
      {"true", gettext("A list"),
       gettext(
         "As many phrases as the editor adds, each free text, in their order — symptoms, synonyms."
       ), "hero-list-bullet"}
    ]
  end

  defp multiple_choices(:select, _target) do
    [
      {"false", gettext("One choice"), gettext("A single option — a status, a size."),
       "hero-chevron-up-down"},
      {"true", gettext("Several terms"),
       gettext("As many as the editor picks, as tags, in the order they arrange them."),
       "hero-tag"}
    ]
  end

  defp multiple_choices(:user, _target) do
    [
      {"false", gettext("One person"),
       gettext("A single person on the site — an owner, a reviewer."), "hero-user"},
      {"true", gettext("Several people"),
       gettext("As many people as the editor picks, in the order they arrange them."),
       "hero-user-group"}
    ]
  end

  defp multiple_choices(type, _target) when type in @typed_list_types do
    [
      {"false", gettext("One value"), gettext("A single value."), "hero-minus"},
      {"true", gettext("A list"),
       gettext(
         "As many values as the editor adds, each checked as a single one would be, in their order — dates, links, numbers."
       ), "hero-list-bullet"}
    ]
  end

  # Named after what the field connects, as a relationship ("One Page",
  # "Several Pages") rather than as a data shape, once the target is picked.
  defp multiple_choices(_reference, target) when is_binary(target) do
    [
      {"false", gettext("One %{type}", type: target),
       gettext("Editors connect a single %{type} — an author, a parent product.", type: target),
       "hero-link"},
      {"true", gettext("Several %{type} records", type: target),
       gettext("Editors connect as many as you allow, in the order they choose."),
       "hero-queue-list"}
    ]
  end

  defp multiple_choices(_reference, _target) do
    [
      {"false", gettext("A single item"), gettext("One record — an author, a parent product."),
       "hero-link"},
      {"true", gettext("A list"),
       gettext("Several records, in the order the editor arranges them."), "hero-queue-list"}
    ]
  end

  defp narrowing_warning({:held, _type}),
    do:
      gettext(
        "This field's type no longer takes a list. Saving keeps only the first item of each list already filled in; the other items are removed from the content."
      )

  defp narrowing_warning(:media),
    do:
      gettext(
        "Saving keeps only the first image of each gallery already filled in. The others are removed from the content, not from the media library."
      )

  defp narrowing_warning(:group),
    do:
      gettext(
        "Saving keeps only the first row of each list already filled in. The other rows are removed from the content."
      )

  defp narrowing_warning(type) when type == :string or type in @typed_list_types,
    do:
      gettext(
        "Saving keeps only the first item of each list already filled in. The other items are removed from the content."
      )

  defp narrowing_warning(:user),
    do:
      gettext(
        "Saving keeps only the first person of each list already filled in. The others are removed from the content; their accounts are not touched."
      )

  defp narrowing_warning(:select),
    do:
      gettext(
        "Saving keeps only the first term of each list already filled in. The other terms are removed from the content."
      )

  defp narrowing_warning(:reference),
    do:
      gettext(
        "Saving keeps only the first item of each list already filled in. The others are unlinked from the content; the records themselves are not touched."
      )

  attr :field, Phoenix.HTML.FormField, required: true
  attr :names, :list, required: true

  # The heading the field is filed under in the content editor (`section`),
  # with the site's headings in use as suggestions.
  defp section_input(assigns) do
    assigns = assign(assigns, :list_id, "#{assigns.field.id}-sections")

    ~H"""
    <div>
      <.input
        field={@field}
        label={gettext("Section")}
        list={@list_id}
        autocomplete="off"
        placeholder={gettext("e.g. Identity, Safety")}
        hint={
          gettext(
            "Editors see fields with the same section together, under one heading or tab. Choose how each section is shown in the type's Sections panel, below its fields."
          )
        }
      />
      <datalist id={@list_id}>
        <option :for={name <- @names} value={name} />
      </datalist>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true

  # How a `:text` field is edited (`format`): with the formatting toolbar, or
  # as plain text. Shown only for that type; the value is stored on every
  # definition and read only by a `:text` one.
  defp text_format_field(assigns) do
    assigns = assign(assigns, :format, to_string(assigns.form[:format].value || "rich"))

    ~H"""
    <fieldset :if={to_string(@form[:field_type].value) == "text"} class="sm:col-span-2">
      <legend class="mb-1 block text-sm font-medium">{gettext("Editing")}</legend>
      <div class="grid gap-2 sm:grid-cols-2">
        <label
          :for={{value, title, hint, icon} <- text_format_choices()}
          for={"#{@id}-#{value}"}
          class={[
            "flex cursor-pointer items-start gap-3 rounded-lg border p-3 transition-colors",
            if(@format == value,
              do: "border-primary bg-primary/5",
              else: "border-base-content/15 hover:border-base-content/30"
            )
          ]}
        >
          <input
            type="radio"
            id={"#{@id}-#{value}"}
            name={@form[:format].name}
            value={value}
            checked={@format == value}
            class="mt-0.5 size-4 accent-primary"
          />
          <span class="min-w-0">
            <span class="flex items-center gap-1.5 text-sm font-medium">
              <.icon name={icon} class="size-4 text-base-content/60" />
              {title}
            </span>
            <span class="mt-0.5 block text-xs text-base-content/70">{hint}</span>
          </span>
        </label>
      </div>
      <.newer_setting_note
        field={@form[:format]}
        id={"#{@id}-newer"}
        acts_as={
          gettext("Until you choose one of these, editors see the stored text, tags included.")
        }
      />
    </fieldset>
    """
  end

  defp text_format_choices do
    [
      {"rich", gettext("Formatted text"),
       gettext("A toolbar for bold, italic, links and lists. Stored as HTML."), "hero-bold"},
      {"plain", gettext("Plain text"),
       gettext("A plain box, stored exactly as typed — for a note or a code."),
       "hero-bars-3-bottom-left"}
    ]
  end

  attr :form, :any, required: true
  attr :id, :string, required: true

  # Which editor input the field uses (`widget`, #2284): a card per input its
  # settings offer (`FieldWidgets.allowed/1`), the type's default first and
  # posting `""`. Shown only when there is a choice, so it follows the type,
  # `multiple` and `format` above it. Checkboxes stay listed, disabled, while
  # editors may add terms of their own; a card drawing one input per option
  # says when the field lists too many for it. A line under the legend says
  # the choice is editor-only (#2674). The cards are asked of the whole
  # definition the save checks (`form_widget_subject/1`, #2883). Public for
  # its test: the page itself drops a widget the settings don't offer
  # (`validate_definition/2`), so the state with an error and no cards has no
  # ordinary path through it.
  @doc false
  def widget_field(assigns) do
    subject = form_widget_subject(assigns.form)
    allowed = FieldWidgets.allowed(subject)
    # The cards a choice of `allow_custom` would offer: checkboxes stay on
    # view, disabled, so the conflict is named rather than hidden.
    listed = FieldWidgets.allowed(%{subject | allow_custom: false})
    default = List.first(listed)

    assigns =
      assigns
      |> assign(:selected, FieldWidgets.resolve(subject) || default)
      |> assign(:default, default)
      # A refused widget must say why, even when the field no longer offers a
      # choice at all. The page drops one the settings don't offer
      # (`validate_definition/2`), so only a form validated elsewhere has one.
      |> assign(:errors, Enum.map(assigns.form[:widget].errors, &translate_error/1))
      |> assign(:cap_hint, if(FieldWidgets.too_many_options?(subject), do: cap_hint(subject)))
      |> assign(
        :choices,
        for name <- listed do
          {title, hint, icon} = widget_choice(subject, name)
          {name, title, hint, icon, name not in allowed}
        end
      )

    ~H"""
    <fieldset
      :if={length(@choices) > 1 or @errors != []}
      id={@id}
      class="sm:col-span-2"
      aria-describedby={if length(@choices) > 1, do: "#{@id}-help"}
    >
      <legend class="mb-1 block text-sm font-medium">{gettext("Editor input")}</legend>
      <p :if={length(@choices) > 1} id={"#{@id}-help"} class="mb-2 text-xs text-base-content/70">
        {gettext("How editors fill this in. The type and text format of the field stay as they are.")}
      </p>
      <div :if={length(@choices) > 1} class="grid gap-2 sm:grid-cols-3">
        <label
          :for={{name, title, hint, icon, disabled?} <- @choices}
          for={"#{@id}-#{name}"}
          class={[
            "flex items-start gap-3 rounded-lg border p-3 transition-colors",
            cond do
              disabled? -> "cursor-not-allowed border-base-content/10 opacity-70"
              @selected == name -> "cursor-pointer border-primary bg-primary/5"
              true -> "cursor-pointer border-base-content/15 hover:border-base-content/30"
            end
          ]}
        >
          <input
            type="radio"
            id={"#{@id}-#{name}"}
            name={@form[:widget].name}
            value={if name == @default, do: "", else: name}
            checked={@selected == name and not disabled?}
            disabled={disabled?}
            class="mt-0.5 size-4 accent-primary"
          />
          <span class="min-w-0">
            <span class="flex items-center gap-1.5 text-sm font-medium">
              <.icon name={icon} class="size-4 text-base-content/70" />
              {title}
            </span>
            <span :if={hint} class="mt-0.5 block text-xs text-base-content/70">{hint}</span>
            <span
              :if={disabled?}
              id={"#{@id}-#{name}-conflict"}
              class="mt-0.5 block text-xs text-base-content/70"
            >
              {gettext("Not while editors can add new terms.")}
            </span>
            <span
              :if={@cap_hint && FieldWidgets.per_option?(name) && not disabled?}
              id={"#{@id}-#{name}-cap"}
              class="mt-0.5 flex items-start gap-1 text-xs text-warning-ink"
            >
              <.icon name="hero-exclamation-triangle" class="mt-px size-3.5 shrink-0" />
              {@cap_hint}
            </span>
          </span>
        </label>
      </div>
      <p :for={error <- @errors} class="mt-1 flex items-center gap-1.5 text-sm text-error">
        <.icon name="hero-exclamation-circle" class="size-4 shrink-0" />{error}
      </p>
    </fieldset>
    """
  end

  # What a radios, buttons or checkboxes card says on a field listing more
  # options than the editor draws one input each for (`FieldWidgets.effective/1`).
  defp cap_hint(%{multiple: true}),
    do:
      gettext("Over %{count} options — the editor shows tags instead.",
        count: FieldWidgets.option_cap()
      )

  defp cap_hint(_subject),
    do:
      gettext("Over %{count} options — the editor shows a dropdown instead.",
        count: FieldWidgets.option_cap()
      )

  # The card for one widget: its title, a line on when to pick it, an icon.
  # Core widgets are named here (translated); a plugin's by its own label,
  # or its machine name humanized.
  defp widget_choice(%{field_type: :select, multiple: true}, "tags"),
    do: {gettext("Tags"), gettext("Picked terms as chips, with a search box."), "hero-tag"}

  defp widget_choice(%{field_type: :select, multiple: true}, "checkboxes"),
    do:
      {gettext("Checkboxes"), gettext("A box to tick beside every option."), "hero-check-circle"}

  defp widget_choice(%{field_type: :select}, "dropdown"),
    do:
      {gettext("Dropdown"),
       gettext("A menu that opens on click — compact for any number of options."),
       "hero-chevron-up-down"}

  defp widget_choice(%{field_type: :select}, "radios"),
    do:
      {gettext("Radio buttons"), gettext("Every option on view, one per line."),
       "hero-list-bullet"}

  defp widget_choice(%{field_type: :select}, "buttons"),
    do:
      {gettext("Buttons"),
       gettext("Every option on view as a row of buttons — for a few short ones."),
       "hero-squares-2x2"}

  defp widget_choice(%{field_type: type}, "number") when type in [:integer, :float],
    do:
      {gettext("Number box"), gettext("A box to type the number in, with spin arrows."),
       "hero-hashtag"}

  defp widget_choice(%{field_type: type}, "slider") when type in [:integer, :float],
    do:
      {gettext("Slider"),
       gettext("Drag along the range from the minimum to the maximum, with the value beside it."),
       "hero-adjustments-horizontal"}

  defp widget_choice(%{field_type: :text}, "textarea"),
    do:
      {gettext("Several lines"), gettext("A box that grows with the text."),
       "hero-bars-3-bottom-left"}

  defp widget_choice(%{field_type: :text}, "single_line"),
    do:
      {gettext("One line"),
       gettext("A single-line box. Text that already has line breaks still opens on several."),
       "hero-minus"}

  defp widget_choice(%{field_type: :reference}, "autocomplete"),
    do:
      {gettext("Search as you type"), gettext("A search box that finds the record by its title."),
       "hero-magnifying-glass"}

  defp widget_choice(%{field_type: :reference}, "dropdown"),
    do:
      {gettext("Dropdown list"),
       gettext(
         "Every record to link to in one list — for a short one. Past 100, the editor searches instead."
       ), "hero-chevron-up-down"}

  defp widget_choice(subject, name) do
    label = Map.get(FieldWidgets.plugin_labels(subject), name) || Phoenix.Naming.humanize(name)
    {label, nil, "hero-puzzle-piece"}
  end

  # The label of the widget a stored definition uses, for its row in the list
  # of fields — only when it isn't the type's default.
  defp widget_badge(definition) do
    widget = FieldWidgets.resolve(definition)

    if widget && widget != FieldWidgets.default(definition),
      do: definition |> widget_choice(widget) |> elem(0)
  end

  attr :form, :any, required: true
  attr :id, :string, required: true

  # Whether delivery carries a plain-text rendition beside a `:text` field's
  # value (`deliver_plain`). Shown only for that type: on any other, nothing
  # is submitted and `Changes.ClearDeliverPlain` drops a stored `true`.
  # `plain_breaks` sits under it, shown once it is ticked — and cleared with
  # it, by the same change.
  defp deliver_plain_field(assigns) do
    assigns = assign(assigns, :plain?, assigns.form[:deliver_plain].value in [true, "true"])

    ~H"""
    <div :if={to_string(@form[:field_type].value) == "text"} class="space-y-2 self-end text-sm">
      <label for={@id} class="flex items-start gap-2">
        <input type="hidden" name={@form[:deliver_plain].name} value="false" />
        <input
          type="checkbox"
          id={@id}
          name={@form[:deliver_plain].name}
          value="true"
          checked={@plain?}
          class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary"
        />
        <span>
          {gettext("Also deliver as plain text")}
          <span class="block text-xs text-base-content/70">
            {gettext(
              "APIs add a copy with HTML tags removed under custom_fields_plain, for apps that cannot render HTML."
            )}
          </span>
        </span>
      </label>
      <label :if={@plain?} for={"#{@id}-breaks"} class="ml-6 flex items-start gap-2">
        <input type="hidden" name={@form[:plain_breaks].name} value="false" />
        <input
          type="checkbox"
          id={"#{@id}-breaks"}
          name={@form[:plain_breaks].name}
          value="true"
          checked={@form[:plain_breaks].value in [true, "true"]}
          class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary"
        />
        <span>
          {gettext("Keep paragraph breaks")}
          <span class="block text-xs text-base-content/70">
            {gettext(
              "A blank line between paragraphs and a new line for each line break, instead of one line."
            )}
          </span>
        </span>
      </label>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true

  # Whether delivery carries a Portable Text rendition beside a rich `:text`
  # field's value (`deliver_portable`). Shown only for a rich one: on a plain
  # field or any other type nothing is submitted and
  # `Changes.ClearDeliverPortable` drops a stored `true`.
  defp deliver_portable_field(assigns) do
    ~H"""
    <label
      :if={
        to_string(@form[:field_type].value) == "text" and
          to_string(@form[:format].value || "rich") == "rich"
      }
      for={@id}
      class="flex items-start gap-2 self-end text-sm"
    >
      <input type="hidden" name={@form[:deliver_portable].name} value="false" />
      <input
        type="checkbox"
        id={@id}
        name={@form[:deliver_portable].name}
        value="true"
        checked={@form[:deliver_portable].value in [true, "true"]}
        class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary"
      />
      <span>
        {gettext("Also deliver as Portable Text")}
        <span class="block text-xs text-base-content/70">
          {gettext(
            "APIs add the formatting as structured data under custom_fields_portable, for apps that render rich text natively."
          )}
        </span>
      </span>
    </label>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true

  # Whether the fired `:llm` and `:json_ld` artifacts carry the field's text
  # (`deliver_llm`, #2282). Shown for the types that have text to carry; on any
  # other type nothing is submitted and `Changes.ClearDeliverLlm` drops a
  # stored `true`. The help text says plainly that a container's text
  # sub-fields all go public.
  defp deliver_llm_field(assigns) do
    ~H"""
    <label
      :if={to_string(@form[:field_type].value) in ["string", "text", "flexible", "group"]}
      for={@id}
      class="flex items-start gap-2 self-end text-sm"
    >
      <input type="hidden" name={@form[:deliver_llm].name} value="false" />
      <input
        type="checkbox"
        id={@id}
        name={@form[:deliver_llm].name}
        value="true"
        checked={@form[:deliver_llm].value in [true, "true"]}
        class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary"
      />
      <span>
        {gettext("Include in AI-readable outputs")}
        <span class="block text-xs text-base-content/70">
          {gettext(
            "Adds this field's text to the Markdown and structured data that answer engines read. For a group or flexible field, every text sub-field is included, and is public."
          )}
        </span>
      </span>
    </label>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :nested?, :boolean, default: false

  # The value constraints of a field (#2276), as a fieldset of the inputs its
  # type takes: bounds for a number, length and pattern for text, and whether
  # every value must be unique. The server stays the authority; a constraint
  # the type doesn't take is not offered (and `unpack_validation/1` drops it).
  defp validation_field(assigns) do
    type = to_string(assigns.form[:field_type].value)
    format = assigns.form[:format].value |> to_string() |> format_atom()
    keys = FieldConstraints.allowed_keys(type_atom(type), format)
    multiple? = assigns.form[:multiple].value in [true, "true"]
    validation = FieldConstraints.normalize(assigns.form[:validation].value)

    errors =
      if Phoenix.Component.used_input?(assigns.form[:validation]),
        do: Enum.map(assigns.form[:validation].errors, fn {message, _opts} -> message end),
        else: []

    assigns =
      assigns
      |> assign(:type, type)
      |> assign(:keys, keys)
      |> assign(:number?, type in ["integer", "float"])
      |> assign(:unique?, "unique" in keys and not assigns.nested? and not multiple?)
      |> assign(:validation, validation)
      |> assign(:errors, errors)
      |> assign(:name, assigns.form[:validation].name)

    ~H"""
    <fieldset
      :if={@keys != []}
      id={@id}
      class="rounded-lg border border-base-content/10 bg-base-200/40 p-3 sm:col-span-2"
    >
      <legend class="px-1 text-sm font-medium">
        {gettext("Validation")}
        <span class="font-normal text-base-content/70">{gettext("(optional)")}</span>
      </legend>
      <div class="grid gap-3 sm:grid-cols-2">
        <.input
          :if={"min" in @keys}
          id={"#{@id}-min"}
          name={"#{@name}[min]"}
          value={@validation["min"]}
          type="number"
          step={if @type == "integer", do: "1", else: "any"}
          label={gettext("Minimum value")}
          placeholder={gettext("No minimum")}
          errors={key_errors(@errors, "min")}
        />
        <.input
          :if={"max" in @keys}
          id={"#{@id}-max"}
          name={"#{@name}[max]"}
          value={@validation["max"]}
          type="number"
          step={if @type == "integer", do: "1", else: "any"}
          label={gettext("Maximum value")}
          placeholder={gettext("No limit")}
          errors={key_errors(@errors, "max")}
        />
        <.input
          :if={@number?}
          field={@form[:step]}
          id={"#{@id}-step"}
          type="number"
          min="0"
          step="any"
          label={gettext("Step")}
          placeholder={if @type == "integer", do: "1", else: gettext("Any value")}
          hint={
            gettext("How far the editor's arrows and slider move at a time. Not checked on save.")
          }
        />
        <.input
          :if={@number?}
          field={@form[:prefix]}
          id={"#{@id}-prefix"}
          maxlength="16"
          label={gettext("Prefix")}
          placeholder="$"
          hint={gettext("Shown before the number in the editor.")}
        />
        <.input
          :if={@number?}
          field={@form[:suffix]}
          id={"#{@id}-suffix"}
          maxlength="16"
          label={gettext("Suffix")}
          placeholder="kg"
          hint={gettext("Shown after the number in the editor.")}
        />
        <.input
          :if={"min_length" in @keys}
          id={"#{@id}-min-length"}
          name={"#{@name}[min_length]"}
          value={@validation["min_length"]}
          type="number"
          min="0"
          step="1"
          inputmode="numeric"
          label={gettext("Minimum length")}
          placeholder={gettext("No minimum")}
          errors={key_errors(@errors, "min_length")}
        />
        <.input
          :if={"max_length" in @keys}
          id={"#{@id}-max-length"}
          name={"#{@name}[max_length]"}
          value={@validation["max_length"]}
          type="number"
          min="0"
          step="1"
          inputmode="numeric"
          label={gettext("Maximum length")}
          placeholder={gettext("No limit")}
          errors={key_errors(@errors, "max_length")}
        />
        <.input
          :if={"pattern" in @keys}
          id={"#{@id}-pattern"}
          name={"#{@name}[pattern]"}
          value={@validation["pattern"]}
          label={gettext("Pattern")}
          placeholder="[A-Z]{3}-[0-9]+"
          hint={gettext("A regular expression the whole value must match.")}
          errors={key_errors(@errors, "pattern")}
        />
        <.input
          :if={"pattern_message" in @keys}
          id={"#{@id}-pattern-message"}
          name={"#{@name}[pattern_message]"}
          value={@validation["pattern_message"]}
          label={gettext("Message when it doesn't match")}
          hint={gettext("Shown to editors. Leave empty for the standard message.")}
          errors={key_errors(@errors, "pattern_message")}
        />
        <.input
          :if={"palette" in @keys}
          id={"#{@id}-palette"}
          name={"#{@name}[palette]"}
          value={palette_text(@validation["palette"])}
          type="textarea"
          rows="2"
          label={gettext("Palette")}
          placeholder="#0f172a, #2563eb, #f59e0b"
          hint={
            gettext(
              "Hex colors editors may choose, separated by commas (up to 64). Leave empty to allow any color."
            )
          }
          errors={key_errors(@errors, "palette")}
        />
        <.input
          :if={"json_schema" in @keys}
          id={"#{@id}-json-schema"}
          name={"#{@name}[json_schema]"}
          value={schema_text(@validation["json_schema"])}
          type="textarea"
          rows="8"
          class="field-input font-mono text-xs"
          label={gettext("JSON Schema")}
          placeholder={~s({"type": "object", "required": ["id"]})}
          hint={
            gettext(
              "Every write is checked against it (JSON Schema draft 2020-12, up to 16 KB). References must point inside the schema; nothing is fetched. Leave empty for no check."
            )
          }
          errors={key_errors(@errors, "json_schema")}
        />
        <label :if={@unique?} for={"#{@id}-unique"} class="flex items-start gap-2 text-sm">
          <input type="hidden" name={"#{@name}[unique]"} value="false" />
          <input
            type="checkbox"
            id={"#{@id}-unique"}
            name={"#{@name}[unique]"}
            value="true"
            checked={@validation["unique"] == true}
            class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary"
          />
          <span>
            {gettext("Unique")}
            <span class="block text-xs text-base-content/70">
              {gettext("No two documents of this type and language may hold the same value.")}
            </span>
          </span>
        </label>
      </div>
      <p
        :for={message <- other_errors(@errors, @keys)}
        class="mt-2 text-sm text-error"
        role="alert"
      >
        {message}
      </p>
    </fieldset>
    """
  end

  defp palette_text(colors) when is_list(colors), do: Enum.join(colors, ", ")
  defp palette_text(text) when is_binary(text), do: text
  defp palette_text(_none), do: nil

  defp schema_text(%{} = schema), do: Jason.encode!(schema, pretty: true)
  defp schema_text(text) when is_binary(text), do: text
  defp schema_text(_none), do: nil

  # A validation error belongs to the input of the constraint it opens with
  # ("pattern is not a valid regular expression: ...").
  defp key_errors(errors, key) do
    Enum.filter(errors, &(constraint_of(&1) == key))
  end

  defp other_errors(errors, keys) do
    Enum.reject(errors, &(constraint_of(&1) in keys))
  end

  defp constraint_of(message) do
    message
    |> String.split(" ", parts: 2)
    |> List.first()
    |> then(&if &1 in FieldConstraints.keys(), do: &1)
  end

  attr :form, :any, required: true
  attr :id, :string, required: true

  # Whether the value is for editors and admins only (#2044,
  # `KilnCMS.CMS.PrivateFields`). Offered for the types that can be private;
  # a `:user` field always is, so it says so instead of asking.
  defp private_field(assigns) do
    type = to_string(assigns.form[:field_type].value)

    # A field another one copies may not turn private
    # (`Validations.DefaultSource`): say so where it was asked for, for a
    # person field too, which has no checkbox.
    assigns =
      assigns
      |> assign(:type, type)
      |> assign(:errors, Enum.map(assigns.form[:private].errors, &translate_error/1))

    ~H"""
    <div :if={@type == "user" or @type in private_types()} class="self-end">
      <p :if={@type == "user"} id={@id} class="flex items-start gap-2 text-sm">
        <.icon name="hero-lock-closed" class="mt-0.5 size-4 text-base-content/60" />
        <span>
          {gettext("Private")}
          <span class="block text-xs text-base-content/70">
            {gettext("A person field is always private: only editors and admins see it.")}
          </span>
        </span>
      </p>
      <label
        :if={@type != "user"}
        for={@id}
        class="flex items-start gap-2 text-sm"
      >
        <input type="hidden" name={@form[:private].name} value="false" />
        <input
          type="checkbox"
          id={@id}
          name={@form[:private].name}
          value="true"
          checked={@form[:private].value in [true, "true"]}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && "#{@id}-error"}
          class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary"
        />
        <span>
          {gettext("Private")}
          <span class="block text-xs text-base-content/70">
            {gettext(
              "Only editors and admins see the value. It is left out of the site, every API, feeds and search."
            )}
          </span>
        </span>
      </label>
      <div :if={@errors != []} id={"#{@id}-error"}>
        <p :for={error <- @errors} class="mt-1 flex items-center gap-1.5 text-sm text-error">
          <.icon name="hero-exclamation-circle" class="size-4" />{error}
        </p>
      </div>
    </div>
    """
  end

  defp private_types, do: Enum.map(KilnCMS.CMS.PrivateFields.types(), &to_string/1)

  attr :form, :any, required: true
  attr :id, :string, required: true

  # The choices of a `:select` field, shown only for that type (#1819).
  defp options_field(assigns) do
    ~H"""
    <div :if={select?(@form)} class="sm:col-span-2">
      <label for={@id} class="mb-1 block text-sm font-medium">
        {gettext("Options")}
      </label>
      <textarea
        id={@id}
        name={@form[:options].name}
        rows="3"
        class="field-input"
      >{options_text(@form)}</textarea>
      <p class="mt-1 text-xs text-base-content/70">
        {options_hint(@form)}
      </p>
      <p class="mt-0.5 text-xs text-base-content/70">
        {gettext("To show editors a label, write it after a bar:")}
        <code class="rounded bg-base-200 px-1">clear_heat | Clear heat</code>. {gettext(
          "The value before the bar is what is stored and delivered."
        )}
      </p>
    </div>
    """
  end

  defp options_hint(form) do
    cond do
      form[:allow_custom].value in [true, "true"] and form[:multiple].value in [true, "true"] ->
        gettext(
          "One per line. Suggested to editors, who can also add their own; may be left empty."
        )

      form[:multiple].value in [true, "true"] ->
        gettext("One choice per line. Editors pick any number of these.")

      true ->
        gettext("One choice per line. Editors pick one of these.")
    end
  end

  attr :form, :any, required: true
  attr :siblings, :list, default: []
  attr :dynamic, :boolean, default: false

  # The default value, for the types that take one (#1820), in the input that
  # fits the type: a checkbox for yes-or-no, a number box for numbers, a date
  # picker for dates, and one of the options for a select.
  defp default_field(assigns) do
    assigns =
      assigns
      |> assign(:type, to_string(assigns.form[:field_type].value))
      |> assign(:hint, gettext("Used when an editor leaves this field empty."))

    ~H"""
    <.default_source_field
      :if={@dynamic and source_choices(@type) != []}
      form={@form}
      type={@type}
      siblings={@siblings}
    />
    <div
      :if={default?(@form) and not dynamic_default?(@form)}
      class={@type == "boolean" && "self-end"}
    >
      <label :if={@type == "boolean"} class="flex items-center gap-2 text-sm">
        <input type="hidden" name={@form[:default].name} value="" />
        <input
          type="checkbox"
          id={@form[:default].id}
          name={@form[:default].name}
          value="true"
          checked={@form[:default].value in [true, "true"]}
          class="size-4 rounded border border-base-content/30 accent-primary"
        />
        {gettext("Ticked by default")}
      </label>
      <.input
        :if={@type == "select"}
        field={@form[:default]}
        type="select"
        label={gettext("Default value")}
        options={option_choices(@form)}
        prompt={gettext("— No default —")}
        hint={@hint}
      />
      <.input
        :if={@type not in ["boolean", "select"]}
        field={@form[:default]}
        type={default_input_type(@type)}
        step={default_input_step(@type)}
        label={gettext("Default value")}
        hint={@hint}
      />
    </div>
    """
  end

  attr :form, :any, required: true
  attr :type, :string, required: true
  attr :siblings, :list, required: true

  # Where a new record's value comes from (#2286): a fixed value (the input
  # below), or one of the closed set of dynamic sources the type can take.
  defp default_source_field(assigns) do
    assigns =
      assigns
      |> assign(:choices, source_choices(assigns.type))
      |> assign(:copyable, copyable(assigns.siblings, assigns.type, assigns.form))

    ~H"""
    <div class="grid gap-3 sm:col-span-2 sm:grid-cols-2">
      <.input
        field={@form[:default_source]}
        type="select"
        label={gettext("Default comes from")}
        options={
          with_newer_option([{gettext("A fixed value"), ""} | @choices], @form[:default_source])
        }
        hint={gettext("Applied when a new record leaves this field empty — never on later edits.")}
      />
      <.input
        :if={to_string(@form[:default_source].value) == "copy_of"}
        field={@form[:default_field]}
        type="select"
        label={gettext("Field to copy")}
        options={@copyable}
        prompt={gettext("— Choose a field —")}
      />
    </div>
    """
  end

  defp blank_source(%{"default_source" => ""} = params),
    do: Map.put(params, "default_source", nil)

  defp blank_source(params), do: params

  defp dynamic_default?(form), do: to_string(form[:default_source].value) not in ["", "nil"]

  defp source_choices(type) do
    type
    |> safe_type()
    |> DynamicDefaults.sources_for()
    |> Enum.map(&{source_label(&1), to_string(&1)})
  end

  defp safe_type(type) do
    Enum.find(DynamicDefaults.copy_types(), &(to_string(&1) == type))
  end

  defp source_label(:today), do: gettext("Today's date")
  defp source_label(:now), do: gettext("The current date and time")
  defp source_label(:current_user), do: gettext("The user creating the record")
  defp source_label(:site_locale), do: gettext("The site's default language")
  defp source_label(:copy_of), do: gettext("A copy of another field")

  # The siblings a `:copy_of` may name: the same single-valued type, not
  # itself a copy, and not private unless this field is too
  # (`Validations.DefaultSource`). A Person field is always private.
  defp copyable(siblings, type, form) do
    private? = type == "user" or form[:private].value in [true, "true"]

    for s <- siblings,
        to_string(s.field_type) == type,
        not s.multiple,
        s.default_source != :copy_of,
        private? or not s.private,
        do: {s.label, s.name}
  end

  defp default_input_type("integer"), do: "number"
  defp default_input_type("float"), do: "number"
  defp default_input_type("date"), do: "date"
  defp default_input_type("datetime"), do: "datetime-local"
  defp default_input_type("url"), do: "url"
  defp default_input_type(_type), do: "text"

  defp default_input_step("integer"), do: "1"
  defp default_input_step("float"), do: "any"
  defp default_input_step(_type), do: nil

  attr :value, :string, required: true
  attr :label, :string, required: true
  attr :scopes, :list, required: true
  attr :chip, :boolean, default: false

  defp scope_checkbox(assigns) do
    ~H"""
    <label class={[
      "flex items-center gap-2 text-sm",
      @chip &&
        [
          "cursor-pointer rounded-full border px-3 py-1 transition-colors",
          if(@value in @scopes,
            do: "border-primary bg-primary/5 text-base-content",
            else: "border-base-content/15 text-base-content/80 hover:border-base-content/30"
          )
        ]
    ]}>
      <input
        type="checkbox"
        name="field_definition[scopes][]"
        value={@value}
        checked={@value in @scopes}
        class="size-4 rounded border border-base-content/30 accent-primary"
      />
      {@label}
    </label>
    """
  end

  # A DOM-safe id for one type's list.
  defp group_dom_id({:compiled, type}), do: "type-#{type}"
  defp group_dom_id({:dynamic, id}), do: "def-#{id}"

  defp editing?(nil, _id), do: false
  defp editing?(%{id: id}, id), do: true
  defp editing?(_edit, _id), do: false

  # --- render ----------------------------------------------------------------

  # What the item-type and sub-field panels read, which nest inside each other
  # (an item type's sub-field may be a flexible field with panels of its own),
  # so it travels as one map.
  defp panel_ctx(assigns) do
    Map.take(assigns, [
      :item_types,
      :link_fields,
      :link_form,
      :item_form,
      :delete_confirm,
      :retype,
      :target_types
    ])
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :ctx, panel_ctx(assigns))

    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:fields}
    >
      <div class="space-y-8">
        <div>
          <Layouts.console_crumb
            current_user={@current_user}
            current_org={@current_org}
            active={:fields}
          />
          <h1 class="mt-1 text-2xl font-semibold">{gettext("Custom fields")}</h1>
          <p class="text-sm text-base-content/70">
            {gettext(
              "Add typed fields to a content type without a code change. Editors fill them in the content editor; values are validated against these definitions."
            )}
          </p>
          <p class="mt-1 text-sm">
            <.link navigate={~p"/editor/fields/sync"} id="fields-sync-link" class="underline">
              {gettext("Sync definitions from a file")}
            </.link>
          </p>
        </div>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">{gettext("Add a field")}</h2>
          <.form
            for={@form}
            id="new-field-form"
            phx-change="validate"
            phx-submit="create"
            class="card card-pad grid gap-4 sm:grid-cols-2"
          >
            <.kind_field form={@form} id="new-field-kind" />
            <%= if reference?(@form) do %>
              <input type="hidden" name={@form[:field_type].name} value="reference" />
              <.relationship_sides
                form={@form}
                id="new-field-sides"
                targets_id="new-field-targets"
                target_types={@target_types}
                content_types={@content_types}
                dynamic_types={@dynamic_types}
                scopes={@scopes}
                scope_error={@scope_error}
                source={scopes_label(@scopes, @content_types, @dynamic_types)}
              />
              <.relationship_counts
                form={@form}
                id="new-field-counts"
                multiple_id="new-field-multiple"
                target_types={@target_types}
                source={scopes_label(@scopes, @content_types, @dynamic_types)}
              />
              <.relationship_names
                form={@form}
                id="new-field-names"
                inverse_id="new-field-inverse"
                target_types={@target_types}
                source={scopes_label(@scopes, @content_types, @dynamic_types)}
                name?
                name_clash={name_clash(@form, @scopes, @content_types, @dynamic_types)}
              />
              <.relationship_rules
                form={@form}
                id="new-field-rules"
                target_types={@target_types}
                catalog={@selection_catalog}
              />
            <% else %>
              <fieldset class="sm:col-span-2">
                <legend class="mb-1 block text-sm font-medium">
                  {gettext("Content types")}
                </legend>
                <p class="mb-2 text-xs text-base-content/70">
                  {gettext(
                    "Tick every type that should carry this field. Each gets its own copy under the same machine name, which you can then change on its own."
                  )}
                </p>
                <input type="hidden" name="field_definition[scopes][]" value="" />
                <div class="grid gap-x-4 gap-y-1 sm:grid-cols-3">
                  <.scope_checkbox
                    :for={ct <- @content_types}
                    value={to_string(ct.type)}
                    label={ct.label}
                    scopes={@scopes}
                  />
                  <.scope_checkbox
                    :for={dt <- @dynamic_types}
                    value={"def:#{dt.definition.id}"}
                    label={dt.label}
                    scopes={@scopes}
                  />
                </div>
                <p :if={@scope_error} class="mt-1.5 flex items-center gap-2 text-sm text-error">
                  <.icon name="hero-exclamation-circle" class="size-5" />
                  {@scope_error}
                </p>
              </fieldset>
              <.input field={@form[:label]} label={gettext("Label")} placeholder="Shoe size" />
              <.input
                field={@form[:name]}
                label={gettext("Machine name")}
                placeholder="shoe_size"
                hint={gettext("Filled in from the label until you change it.")}
              />
              <.builtin_name_warning
                id="new-field-builtin-name"
                name={@form[:name].value}
                types={name_clash(@form, @scopes, @content_types, @dynamic_types)}
              />
              <.input
                field={@form[:field_type]}
                type="select"
                label={gettext("Field type")}
                options={value_type_options(@field_types)}
                hint={type_description(@form[:field_type].value, @field_types)}
              />
              <.compute_builder
                :if={computed?(@form)}
                form={@form}
                builder={@builder}
                ctx={@builder_ctx}
                recipes={@recipes}
                categories={@function_categories}
                id="new-field"
              />
              <.multiple_field form={@form} id="new-field-multiple" target_types={@target_types} />
            <% end %>
            <.input field={@form[:help_text]} label={gettext("Help text")} />
            <.section_input field={@form[:section]} names={@section_names} />
            <.width_input field={@form[:width]} />
            <.localization_input field={@form[:localization]} />
            <.options_field form={@form} id="new-field-options" />
            <.default_field form={@form} siblings={@copy_siblings} dynamic />
            <.text_format_field form={@form} id="new-field-format" />
            <.widget_field form={@form} id="new-field-widget" />
            <.deliver_plain_field form={@form} id="new-field-deliver-plain" />
            <.deliver_portable_field form={@form} id="new-field-deliver-portable" />
            <.deliver_llm_field form={@form} id="new-field-deliver-llm" />
            <.validation_field form={@form} id="new-field-validation" />
            <.private_field form={@form} id="new-field-private" />
            <label class="flex items-center gap-2 self-end text-sm">
              <input type="hidden" name="field_definition[required]" value="false" />
              <input
                type="checkbox"
                name="field_definition[required]"
                value="true"
                checked={@form[:required].value in [true, "true"]}
                class="size-4 rounded border border-base-content/30 accent-primary"
              />
              {gettext("Required")}
            </label>
            <.conditions_field
              :if={conditions?(@form)}
              id="new-field-conditions"
              form={@form}
              state={@conds}
              siblings={@cond_siblings}
              ctx="create"
            />
            <label :if={!flexible?(@form)} class="flex items-center gap-2 self-end text-sm">
              <input type="hidden" name="field_definition[names_record]" value="false" />
              <input
                type="checkbox"
                name="field_definition[names_record]"
                value="true"
                checked={@form[:names_record].value in [true, "true"]}
                class="size-4 rounded border border-base-content/30 accent-primary"
              />
              {gettext("Names the record (search finds it by this value)")}
            </label>
            <label class="flex items-center gap-2 self-end text-sm">
              <input type="hidden" name="field_definition[searchable]" value="false" />
              <input
                type="checkbox"
                name="field_definition[searchable]"
                value="true"
                checked={@form[:searchable].value in [true, "true"]}
                class="size-4 rounded border border-base-content/30 accent-primary"
              />
              {gettext("Searchable (search indexes this value as text)")}
            </label>
            <.relationship_summary
              form={@form}
              id="new-field-summary"
              source={scopes_label(@scopes, @content_types, @dynamic_types)}
              target_types={@target_types}
            />
            <div class="sm:col-span-2">
              <.button type="submit" variant="primary">{gettext("Add field")}</.button>
            </div>
          </.form>
        </section>

        <section class="space-y-6">
          <h2 class="text-lg font-medium">{gettext("Defined fields")}</h2>

          <.empty_state
            :if={@grouped == []}
            icon="hero-adjustments-horizontal"
            title={gettext("No custom fields yet")}
          >
            {gettext("Add a field above to collect structured metadata on content.")}
          </.empty_state>

          <p :if={@grouped != []} class="text-sm text-base-content/70">
            {gettext(
              "Fields appear in the editor in this order. Drag a field by its handle, or use the arrows, to move it."
            )}
          </p>

          <div
            :for={{scope, definitions} <- @grouped}
            data-field-group={group_heading(scope, @dynamic_types)}
            class="space-y-3"
          >
            <h3
              id={"fields-heading-#{group_dom_id(scope)}"}
              class="text-sm font-semibold text-base-content/80"
            >
              {group_heading(scope, @dynamic_types)}
            </h3>
            <ul
              id={"fields-#{group_dom_id(scope)}"}
              phx-hook="Sortable"
              aria-labelledby={"fields-heading-#{group_dom_id(scope)}"}
              class="card divide-y divide-base-content/10"
            >
              <li
                :for={{definition, index} <- Enum.with_index(definitions)}
                id={"field-#{definition.id}"}
                data-sort-id={definition.id}
                class="p-4"
              >
                <div
                  :if={!editing?(@edit, definition.id)}
                  class="flex items-start justify-between gap-4"
                >
                  <button
                    type="button"
                    data-drag-handle
                    aria-label={gettext("Drag to reorder %{label}", label: definition.label)}
                    title={gettext("Drag to reorder")}
                    class="-ml-1 cursor-grab rounded p-1 text-base-content/70 hover:bg-base-200 hover:text-base-content active:cursor-grabbing"
                  >
                    <.icon name="hero-bars-2" class="size-4" />
                  </button>
                  <div class="min-w-0 flex-1 space-y-1">
                    <div class="flex flex-wrap items-center gap-2">
                      <span class="font-medium">{definition.label}</span>
                      <code class="text-xs text-base-content/70">{definition.name}</code>
                      <span class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70">
                        {type_label(definition.field_type)}
                      </span>
                      <span
                        :if={definition.field_type == :media and definition.multiple}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("gallery")}
                      </span>
                      <span
                        :if={definition.field_type == :reference and definition.multiple}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("list")}
                      </span>
                      <span
                        :if={definition.field_type == :group and definition.multiple}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("repeating")}
                      </span>
                      <span
                        :if={definition.multiple and scalar_list?(definition.field_type)}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("list")}
                      </span>
                      <span
                        :if={FieldDefinition.held_list?(definition)}
                        id={"field-#{definition.id}-held-list"}
                        title={
                          gettext(
                            "Its type no longer takes a list: the stored lists are kept, read-only. Edit the field to save it as a single value."
                          )
                        }
                        class="rounded bg-warning/20 px-1.5 py-0.5 text-xs text-warning-ink"
                      >
                        {gettext("list (held)")}
                      </span>
                      <span
                        :if={definition.field_type == :select and definition.multiple}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {if definition.allow_custom,
                          do: gettext("tags, open"),
                          else: gettext("several")}
                      </span>
                      <span
                        :if={definition.field_type == :text and definition.format == :plain}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("unformatted")}
                      </span>
                      <span
                        :if={FieldDefinition.unknown_settings(definition) != []}
                        id={"field-#{definition.id}-newer"}
                        title={
                          gettext(
                            "A newer version of Kiln set an option here that this one doesn't know. Edit the field to see it."
                          )
                        }
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("newer setting")}
                      </span>
                      <span
                        :if={widget_badge(definition)}
                        id={"field-#{definition.id}-widget"}
                        title={gettext("The editor input it uses")}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {widget_badge(definition)}
                      </span>
                      <span
                        :if={definition.field_type == :text and definition.deliver_plain}
                        title={gettext("Also delivered as plain text (custom_fields_plain)")}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("plain")}
                      </span>
                      <span
                        :if={definition.field_type == :text and definition.deliver_portable}
                        title={gettext("Also delivered as Portable Text (custom_fields_portable)")}
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("portable")}
                      </span>
                      <span
                        :if={definition.deliver_llm}
                        id={"field-#{definition.id}-deliver-llm"}
                        title={
                          gettext(
                            "Included in the AI-readable outputs (Markdown and structured data)"
                          )
                        }
                        class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        {gettext("AI-readable")}
                      </span>
                      <span
                        :if={definition.section}
                        id={"field-#{definition.id}-section"}
                        title={gettext("The section editors see it under")}
                        class="inline-flex items-center gap-1 rounded bg-primary/10 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        <.icon name="hero-folder" class="size-3" />{definition.section}
                      </span>
                      <span
                        :if={definition.private}
                        id={"field-#{definition.id}-private"}
                        title={gettext("Only editors and admins see the value")}
                        class="inline-flex items-center gap-1 rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                      >
                        <.icon name="hero-lock-closed" class="size-3" />
                        {gettext("private")}
                      </span>
                      <span
                        :if={definition.required}
                        class="rounded bg-warning/20 px-1.5 py-0.5 text-xs text-warning"
                      >
                        {gettext("required")}
                      </span>
                    </div>
                    <p :if={definition.help_text} class="text-xs text-base-content/70">
                      {definition.help_text}
                    </p>
                    <p
                      :if={definition.field_type == :select and definition.options != []}
                      class="text-xs text-base-content/70"
                    >
                      {gettext("Options")}: {options_summary(definition)}
                    </p>
                    <p
                      :if={definition.field_type == :reference}
                      id={"field-#{definition.id}-links"}
                      class="text-xs text-base-content/70"
                    >
                      {reference_summary(definition, @target_types, @dynamic_types)}
                    </p>
                    <p
                      :if={
                        definition.field_type == :reference and
                          target_rules_summary(definition, @target_types) != ""
                      }
                      id={"field-#{definition.id}-rules"}
                      class="text-xs text-base-content/70"
                    >
                      {target_rules_summary(definition, @target_types)}
                    </p>
                    <p
                      :if={
                        definition.field_type == :reference and schema_org_summary(definition) != ""
                      }
                      id={"field-#{definition.id}-schema-org"}
                      class="text-xs text-base-content/70"
                    >
                      {schema_org_summary(definition)}
                    </p>
                    <p :if={definition.compute} class="text-xs text-base-content/70">
                      {gettext("Formula")}: <code>{definition.compute}</code>
                    </p>
                    <p
                      :if={constraints_summary(definition) != ""}
                      id={"field-#{definition.id}-validation"}
                      class="text-xs text-base-content/70"
                    >
                      {constraints_summary(definition)}
                    </p>
                    <p
                      :if={definition.field_type == :group and definition.multiple}
                      id={"field-#{definition.id}-bounds"}
                      class="text-xs text-base-content/70"
                    >
                      {rows_summary(definition)}
                    </p>
                    <p
                      :if={definition.field_type == :flexible}
                      id={"field-#{definition.id}-item-bounds"}
                      class="text-xs text-base-content/70"
                    >
                      {items_summary(definition)}
                    </p>
                  </div>
                  <div class="flex shrink-0 items-center gap-1">
                    <button
                      type="button"
                      phx-click="move_field"
                      phx-value-id={definition.id}
                      phx-value-dir="up"
                      disabled={index == 0}
                      aria-label={gettext("Move %{label} up", label: definition.label)}
                      class="btn btn-sm btn-ghost px-1.5"
                    >
                      <.icon name="hero-chevron-up" class="size-4" />
                    </button>
                    <button
                      type="button"
                      phx-click="move_field"
                      phx-value-id={definition.id}
                      phx-value-dir="down"
                      disabled={index == length(definitions) - 1}
                      aria-label={gettext("Move %{label} down", label: definition.label)}
                      class="btn btn-sm btn-ghost px-1.5"
                    >
                      <.icon name="hero-chevron-down" class="size-4" />
                    </button>
                    <button
                      type="button"
                      id={"field-#{definition.id}-edit"}
                      phx-click="edit"
                      phx-value-id={definition.id}
                      class="btn btn-sm btn-default"
                    >
                      {gettext("Edit")}
                    </button>
                    <%!-- A flexible field's delete counts the items it removes and
                          asks on the page (`item_delete`), not in a browser dialog. --%>
                    <button
                      :if={definition.field_type == :flexible}
                      type="button"
                      id={"field-#{definition.id}-delete"}
                      phx-click="item_delete"
                      phx-value-id={definition.id}
                      aria-label={gettext("Delete field")}
                      class="rounded px-2 py-1 text-xs text-base-content/70 hover:bg-base-200 hover:text-error"
                    >
                      <.icon name="hero-trash" class="size-4" />
                    </button>
                    <button
                      :if={definition.field_type != :flexible}
                      type="button"
                      phx-click="delete"
                      phx-value-id={definition.id}
                      data-confirm={
                        gettext("Delete this field? Existing values stop being delivered.")
                      }
                      data-confirm-action={gettext("Delete field")}
                      data-confirm-danger
                      aria-label={gettext("Delete field")}
                      class="rounded px-2 py-1 text-xs text-base-content/70 hover:bg-base-200 hover:text-error"
                    >
                      <.icon name="hero-trash" class="size-4" />
                    </button>
                  </div>
                </div>
                <%!-- Under the field's row rather than inside its text column,
                      so the list keeps its width beside the buttons on a
                      phone; indented to the text on wider screens. --%>
                <div
                  :if={
                    !editing?(@edit, definition.id) and
                      definition.field_type in [:reference, :group]
                  }
                  class="sm:pl-10"
                >
                  <.link_fields_panel
                    definition={definition}
                    links={Map.get(@link_fields, definition.id, [])}
                    link_form={@link_form}
                    target_types={@target_types}
                    ctx={@ctx}
                  />
                </div>
                <div
                  :if={!editing?(@edit, definition.id) and definition.field_type == :flexible}
                  class="sm:pl-10"
                >
                  <.delete_items_confirm
                    :if={@delete_confirm && @delete_confirm.id == definition.id}
                    pending={@delete_confirm}
                    definition={definition}
                    kind={:flexible}
                  />
                  <.item_types_panel flexible={definition} ctx={@ctx} />
                </div>

                <.form
                  :if={editing?(@edit, definition.id)}
                  for={@edit.form}
                  id={"edit-field-#{definition.id}"}
                  phx-change="validate_edit"
                  phx-submit="save_edit"
                  inert={retyping?(@retype, definition.id)}
                  class="grid gap-4 inert:opacity-70 sm:grid-cols-2"
                >
                  <.kind_field form={@edit.form} id={"edit-field-kind-#{@edit.id}"} />
                  <%= if reference?(@edit.form) do %>
                    <input type="hidden" name={@edit.form[:field_type].name} value="reference" />
                    <.relationship_sides
                      form={@edit.form}
                      id={"edit-field-sides-#{@edit.id}"}
                      targets_id={"edit-field-targets-#{@edit.id}"}
                      target_types={@target_types}
                      source={group_heading(scope_key(definition), @dynamic_types)}
                    />
                    <.relationship_counts
                      form={@edit.form}
                      id={"edit-field-counts-#{@edit.id}"}
                      multiple_id={"edit-field-multiple-#{@edit.id}"}
                      target_types={@target_types}
                      source={group_heading(scope_key(definition), @dynamic_types)}
                    />
                    <.multiple_field
                      form={@edit.form}
                      id={"edit-field-multiple-#{@edit.id}"}
                      stored={definition}
                      target_types={@target_types}
                    />
                    <.relationship_names
                      form={@edit.form}
                      id={"edit-field-names-#{@edit.id}"}
                      inverse_id={"edit-field-inverse-#{@edit.id}"}
                      target_types={@target_types}
                      source={group_heading(scope_key(definition), @dynamic_types)}
                    />
                    <.relationship_rules
                      form={@edit.form}
                      id={"edit-field-rules-#{@edit.id}"}
                      target_types={@target_types}
                      catalog={@selection_catalog}
                    />
                  <% else %>
                    <%!-- A flexible field is never retyped (and nothing becomes one),
                          so its select is read-only; the hidden twin keeps the type
                          in the post. --%>
                    <.input
                      field={@edit.form[:field_type]}
                      type="select"
                      label={gettext("Field type")}
                      options={edit_type_options(@field_types, definition)}
                      hint={
                        if definition.field_type == :flexible,
                          do:
                            gettext(
                              "A flexible field can't be changed to another type, or the other way round. Add a new field and delete this one."
                            ),
                          else: type_description(@edit.form[:field_type].value, @field_types)
                      }
                      disabled={definition.field_type == :flexible}
                    />
                    <input
                      :if={definition.field_type == :flexible}
                      type="hidden"
                      name={@edit.form[:field_type].name}
                      value="flexible"
                    />
                    <.input field={@edit.form[:label]} label={gettext("Label")} />
                    <.compute_builder
                      :if={computed?(@edit.form)}
                      form={@edit.form}
                      builder={@edit.builder}
                      ctx={@edit.ctx}
                      recipes={@recipes}
                      categories={@function_categories}
                      id={"edit-field-#{@edit.id}"}
                    />
                    <.multiple_field
                      form={@edit.form}
                      id={"edit-field-multiple-#{@edit.id}"}
                      stored={definition}
                      target_types={@target_types}
                      formula_readers={formula_readers(definitions, definition)}
                    />
                  <% end %>
                  <.input field={@edit.form[:help_text]} label={gettext("Help text")} />
                  <.section_input field={@edit.form[:section]} names={@section_names} />
                  <.width_input field={@edit.form[:width]} />
                  <.localization_input field={@edit.form[:localization]} />
                  <.options_field form={@edit.form} id={"edit-field-options-#{@edit.id}"} />
                  <.default_field form={@edit.form} siblings={@edit.copy_siblings} dynamic />
                  <.text_format_field form={@edit.form} id={"edit-field-format-#{@edit.id}"} />
                  <.widget_field form={@edit.form} id={"edit-field-widget-#{@edit.id}"} />
                  <.deliver_plain_field
                    form={@edit.form}
                    id={"edit-field-deliver-plain-#{@edit.id}"}
                  />
                  <.deliver_portable_field
                    form={@edit.form}
                    id={"edit-field-deliver-portable-#{@edit.id}"}
                  />
                  <.deliver_llm_field form={@edit.form} id={"edit-field-deliver-llm-#{@edit.id}"} />
                  <.validation_field
                    form={@edit.form}
                    id={"edit-field-validation-#{@edit.id}"}
                  />
                  <.private_field form={@edit.form} id={"edit-field-private-#{@edit.id}"} />
                  <label class="flex items-center gap-2 self-end text-sm">
                    <input type="hidden" name="field_definition[required]" value="false" />
                    <input
                      type="checkbox"
                      name="field_definition[required]"
                      value="true"
                      checked={@edit.form[:required].value in [true, "true"]}
                      class="size-4 rounded border border-base-content/30 accent-primary"
                    />
                    {gettext("Required")}
                  </label>
                  <.conditions_field
                    :if={conditions?(@edit.form)}
                    id={"edit-field-conditions-#{@edit.id}"}
                    form={@edit.form}
                    state={@edit.conds}
                    siblings={@edit.cond_siblings}
                    ctx="edit"
                  />
                  <.relationship_summary
                    form={@edit.form}
                    id={"edit-field-summary-#{@edit.id}"}
                    source={group_heading(scope_key(definition), @dynamic_types)}
                    target_types={@target_types}
                  />
                  <div class="flex gap-2 sm:col-span-2">
                    <.button type="submit" variant="primary">{gettext("Save")}</.button>
                    <button
                      type="button"
                      phx-click="cancel_edit"
                      class="btn btn-sm btn-default"
                    >
                      {gettext("Cancel")}
                    </button>
                  </div>
                </.form>
                <.retype_panel
                  :if={@retype && @retype.id == definition.id}
                  retype={@retype}
                  form_id={"edit-field-#{definition.id}"}
                  row_id={"field-#{definition.id}"}
                />
              </li>
            </ul>
            <.section_layouts
              :if={section_names(definitions) != []}
              id={"sections-#{group_dom_id(scope)}"}
              scope={owner_param(scope)}
              heading={group_heading(scope, @dynamic_types)}
              names={section_names(definitions)}
              layouts={Map.get(@field_sections, scope, [])}
            />
          </div>
        </section>

        <section
          :if={@orphaned != []}
          id="orphaned-fields"
          class="space-y-3"
          aria-labelledby="orphaned-fields-heading"
        >
          <div>
            <h2 id="orphaned-fields-heading" class="flex items-center gap-2 text-lg font-medium">
              <.icon name="hero-exclamation-triangle" class="size-5 text-warning" />
              {gettext("Orphaned fields")}
            </h2>
            <p class="text-sm text-base-content/70">
              {gettext(
                "These fields belong to a content type that no longer exists — a removed plugin, or a type that was renamed or deleted. Nothing shows, checks or delivers them. Delete them to tidy up."
              )}
            </p>
          </div>
          <ul class="card divide-y divide-base-content/10 border-warning/40">
            <li :for={definition <- @orphaned} id={"field-#{definition.id}"} class="p-4">
              <div class="flex items-start justify-between gap-4">
                <div class="min-w-0 space-y-1">
                  <div class="flex flex-wrap items-center gap-2">
                    <span class="font-medium">{definition.label}</span>
                    <code class="text-xs text-base-content/70">{definition.name}</code>
                    <span class="rounded bg-warning/20 px-1.5 py-0.5 text-xs text-warning">
                      {gettext("orphaned")}
                    </span>
                  </div>
                  <p class="text-xs text-base-content/70">
                    {gettext("Content type %{type} no longer exists.",
                      type: to_string(definition.content_type)
                    )}
                  </p>
                </div>
                <button
                  type="button"
                  phx-click="delete"
                  phx-value-id={definition.id}
                  data-confirm={gettext("Delete this orphaned field?")}
                  data-confirm-action={gettext("Delete field")}
                  data-confirm-danger
                  aria-label={gettext("Delete orphaned field %{name}", name: definition.name)}
                  class="btn btn-sm btn-default shrink-0 hover:text-error"
                >
                  <.icon name="hero-trash" class="size-4" />
                  {gettext("Delete")}
                </button>
              </div>
            </li>
          </ul>
        </section>

        <section
          :if={@unknown_type != []}
          id="unknown-type-fields"
          class="space-y-3"
          aria-labelledby="unknown-type-fields-heading"
        >
          <div>
            <h2 id="unknown-type-fields-heading" class="flex items-center gap-2 text-lg font-medium">
              <.icon name="hero-exclamation-triangle" class="size-5 text-warning" />
              {gettext("Fields of an unknown type")}
            </h2>
            <p class="text-sm text-base-content/70">
              {gettext(
                "These fields use a field type this version of Kiln doesn't know — one added by a newer version, or by a plugin that is no longer installed. The editor doesn't show them and published pages leave them out, but records keep their values, and the content API still returns a value unless the field is private. Upgrade Kiln or reinstall the plugin to use them again, or delete them to withdraw their values for good."
              )}
            </p>
          </div>
          <ul class="card divide-y divide-base-content/10 border-warning/40">
            <li :for={definition <- @unknown_type} id={"field-#{definition.id}"} class="p-4">
              <div class="flex items-start justify-between gap-4">
                <div class="min-w-0 space-y-1">
                  <div class="flex flex-wrap items-center gap-2">
                    <span class="font-medium">{definition.label}</span>
                    <code class="text-xs text-base-content/70">{definition.name}</code>
                    <span class="rounded bg-warning/20 px-1.5 py-0.5 text-xs text-warning">
                      {gettext("unknown type")}
                    </span>
                  </div>
                  <p class="text-xs text-base-content/70">
                    {gettext("On %{owner}, of type %{type}.",
                      owner: unknown_owner(definition, @definitions, @dynamic_types),
                      type: to_string(definition.field_type)
                    )}
                  </p>
                </div>
                <button
                  type="button"
                  phx-click="delete"
                  phx-value-id={definition.id}
                  data-confirm={
                    gettext(
                      "Delete this field and the values records hold in it? This can't be undone."
                    )
                  }
                  data-confirm-action={gettext("Delete field")}
                  data-confirm-danger
                  aria-label={gettext("Delete field %{name}", name: definition.name)}
                  class="btn btn-sm btn-default shrink-0 hover:text-error"
                >
                  <.icon name="hero-trash" class="size-4" />
                  {gettext("Delete")}
                </button>
              </div>
            </li>
          </ul>
        </section>
      </div>
    </Layouts.console>
    """
  end

  attr :definition, :map, required: true
  attr :links, :list, required: true
  attr :link_form, :any, required: true
  attr :target_types, :list, required: true
  # The state the nested item-type panels of a flexible sub-field read.
  attr :ctx, :map, default: %{}

  # A reference field's link fields (R3), worded for someone setting up a
  # relationship rather than a schema: "Details on each connection". A group's
  # sub-fields are the same list under the group, as "Fields in each row".
  defp link_fields_panel(assigns) do
    group? = assigns.definition.field_type == :group

    assigns =
      assigns
      |> assign(:group?, group?)
      # An item type's sub-fields (#2282): "Fields in each item".
      |> assign(:item?, FieldDefinition.item_type?(assigns.definition))
      |> assign(
        :root,
        if(group?,
          do: "field-#{assigns.definition.id}-sub-fields",
          else: "field-#{assigns.definition.id}-details"
        )
      )
      |> assign(
        :target,
        assigns.definition
        |> FieldDefinition.reference_targets()
        |> Enum.map(&type_label_for(assigns.target_types, &1))
        |> types_phrase()
      )
      |> assign(
        :open,
        assigns.link_form && assigns.link_form.parent == assigns.definition.id &&
          assigns.link_form
      )

    ~H"""
    <div
      id={@root}
      role="group"
      aria-labelledby={"#{@root}-heading"}
      class="mt-3 rounded-md border border-base-content/10 bg-base-200/30 p-3"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h4 id={"#{@root}-heading"} class="text-sm font-medium">
          {cond do
            @item? -> gettext("Fields in each item")
            @group? -> gettext("Fields in each row")
            true -> gettext("Details on each connection")
          end}
        </h4>
        <button
          :if={!(@open && is_nil(@open.id))}
          type="button"
          id={"#{@root}-add"}
          phx-click="link_new"
          phx-value-parent={@definition.id}
          class="inline-flex cursor-pointer items-center gap-1 rounded text-xs font-medium text-primary-ink transition-colors hover:underline"
        >
          <.icon name="hero-plus" class="size-3.5" />
          {if @group?, do: gettext("Add a field"), else: gettext("Add a detail")}
        </button>
      </div>
      <p :if={@item?} class="mt-0.5 text-xs text-base-content/70">
        {gettext(
          "What an editor fills in for each %{type} item. A plain value, an image, a link to one record, or a list of items of its own. Tick Setting on a value that configures the item (a background, a width) rather than content: settings are stored apart from the content.",
          type: @definition.label
        )}
      </p>
      <p :if={@group? and !@item?} class="mt-0.5 text-xs text-base-content/70">
        {if @definition.multiple,
          do:
            gettext(
              "What an editor fills in on every row — an amount, a unit, a note. Plain values only: a row can't hold an image, a link to a record or another group."
            ),
          else:
            gettext(
              "The values this group holds together — a width, a height, a weight. Plain values only: a group can't hold an image, a link to a record or another group."
            )}
      </p>
      <p :if={!@group?} class="mt-0.5 text-xs text-base-content/70">
        {gettext(
          "What an editor fills in for every %{type} this field connects — a quantity, a role, a note. It belongs to the connection, not to either record.",
          type: @target || gettext("record")
        )}
      </p>

      <ol :if={@links != []} id={"#{@root}-list"} class="mt-2 divide-y divide-base-content/10">
        <li :for={{link, index} <- Enum.with_index(@links)} id={"link-field-#{link.id}"} class="py-2">
          <div :if={!(@open && @open.id == link.id)} class="flex items-center justify-between gap-3">
            <div class="flex min-w-0 flex-wrap items-center gap-2 text-sm">
              <span class="font-medium">{link.label}</span>
              <code class="text-xs text-base-content/70">{link.name}</code>
              <span class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70">
                {type_label(link.field_type)}
              </span>
              <span
                :if={link.item_setting}
                id={"link-field-#{link.id}-setting"}
                title={gettext("Stored apart from the item's content")}
                class="rounded bg-primary/10 px-1.5 py-0.5 text-xs text-base-content/70"
              >
                {gettext("setting")}
              </span>
              <span
                :if={widget_badge(link)}
                id={"link-field-#{link.id}-widget"}
                title={gettext("Editor input")}
                class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
              >
                {widget_badge(link)}
              </span>
              <span
                :if={link.required}
                class="rounded bg-warning/20 px-1.5 py-0.5 text-xs text-warning"
              >
                {gettext("required")}
              </span>
              <span
                :if={link.field_type == :select and link.options != []}
                class="text-xs text-base-content/70"
              >
                {options_summary(link)}
              </span>
              <span
                :if={constraints_summary(link) != ""}
                id={"field-#{link.id}-validation"}
                class="text-xs text-base-content/70"
              >
                {constraints_summary(link)}
              </span>
            </div>
            <div class="flex shrink-0 items-center gap-1">
              <button
                type="button"
                phx-click="link_move"
                phx-value-id={link.id}
                phx-value-dir="up"
                disabled={index == 0}
                aria-label={gettext("Move %{label} up", label: link.label)}
                class="btn btn-sm btn-ghost px-1.5"
              >
                <.icon name="hero-chevron-up" class="size-4" />
              </button>
              <button
                type="button"
                phx-click="link_move"
                phx-value-id={link.id}
                phx-value-dir="down"
                disabled={index == length(@links) - 1}
                aria-label={gettext("Move %{label} down", label: link.label)}
                class="btn btn-sm btn-ghost px-1.5"
              >
                <.icon name="hero-chevron-down" class="size-4" />
              </button>
              <button
                type="button"
                id={"link-field-#{link.id}-edit"}
                phx-click="link_edit"
                phx-value-id={link.id}
                class="btn btn-sm btn-default"
              >
                {gettext("Edit")}
              </button>
              <button
                :if={link.field_type == :flexible}
                type="button"
                id={"link-field-#{link.id}-delete"}
                phx-click="item_delete"
                phx-value-id={link.id}
                aria-label={gettext("Delete field %{label}", label: link.label)}
                class="rounded px-2 py-1 text-xs text-base-content/70 hover:bg-base-200 hover:text-error"
              >
                <.icon name="hero-trash" class="size-4" />
              </button>
              <button
                :if={link.field_type != :flexible}
                type="button"
                phx-click="delete"
                phx-value-id={link.id}
                data-confirm={
                  cond do
                    @item? -> gettext("Delete this field? Its value is removed from every item.")
                    @group? -> gettext("Delete this field? Its value is removed from every row.")
                    true -> gettext("Delete this detail? Its value is removed from every connection.")
                  end
                }
                data-confirm-action={gettext("Delete field")}
                data-confirm-danger
                aria-label={
                  if @group?,
                    do: gettext("Delete field %{label}", label: link.label),
                    else: gettext("Delete detail %{label}", label: link.label)
                }
                class="rounded px-2 py-1 text-xs text-base-content/70 hover:bg-base-200 hover:text-error"
              >
                <.icon name="hero-trash" class="size-4" />
              </button>
            </div>
          </div>
          <.link_field_form
            :if={@open && @open.id == link.id}
            form={@open.form}
            id={"link-field-form-#{link.id}"}
            group?={@group?}
            open={@open}
            target_types={@target_types}
            running?={retyping?(@ctx[:retype], link.id)}
          />
          <.retype_panel
            :if={@ctx[:retype] && @ctx.retype.id == link.id}
            retype={@ctx.retype}
            form_id={"link-field-form-#{link.id}"}
            row_id={"link-field-#{link.id}"}
          />
          <%!-- A flexible sub-field of an item type has item types of its own. --%>
          <div :if={link.field_type == :flexible and !(@open && @open.id == link.id)} class="mt-2">
            <.delete_items_confirm
              :if={@ctx[:delete_confirm] && @ctx.delete_confirm.id == link.id}
              pending={@ctx.delete_confirm}
              definition={link}
              kind={:flexible}
            />
            <.item_types_panel flexible={link} ctx={@ctx} />
          </div>
        </li>
      </ol>
      <p :if={@links == [] and !@open} class="mt-2 text-xs text-base-content/70">
        {cond do
          @item? -> gettext("No fields yet — an item of this type is empty until you add one.")
          @group? -> gettext("No fields yet — editors see nothing to fill in until you add one.")
          true -> gettext("No details yet.")
        end}
      </p>
      <.link_field_form
        :if={@open && is_nil(@open.id)}
        form={@open.form}
        id={"link-field-form-new-#{@definition.id}"}
        group?={@group?}
        open={@open}
        target_types={@target_types}
      />
    </div>
    """
  end

  attr :flexible, :map, required: true
  attr :ctx, :map, required: true

  # A flexible field's item types (#2282), worded for someone defining the
  # kinds of item an editor can add: label, machine name, help text and a cap
  # per kind. Each kind opens the "Fields in each item" list under it.
  defp item_types_panel(assigns) do
    flexible = assigns.flexible
    ctx = assigns.ctx

    assigns =
      assigns
      |> assign(:root, "field-#{flexible.id}-item-types")
      |> assign(:items, Map.get(ctx.item_types, flexible.id, []))
      |> assign(:open, ctx.item_form && ctx.item_form.parent == flexible.id && ctx.item_form)

    ~H"""
    <div
      id={@root}
      role="group"
      aria-labelledby={"#{@root}-heading"}
      class="mt-3 rounded-md border border-base-content/10 bg-base-200/30 p-3"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h4 id={"#{@root}-heading"} class="text-sm font-medium">{gettext("Item types")}</h4>
        <button
          :if={!(@open && is_nil(@open.id))}
          type="button"
          id={"#{@root}-add"}
          phx-click="item_type_new"
          phx-value-parent={@flexible.id}
          class="inline-flex cursor-pointer items-center gap-1 rounded text-xs font-medium text-primary-ink transition-colors hover:underline"
        >
          <.icon name="hero-plus" class="size-3.5" />
          {gettext("Add an item type")}
        </button>
      </div>
      <p class="mt-0.5 text-xs text-base-content/70">
        {gettext(
          "The kinds of item an editor can add to this field — a hero, a quote, a feature grid. Each kind has its own fields and settings. The items are data with settings, not page layout: your theme decides how each kind looks."
        )}
      </p>

      <ol :if={@items != []} id={"#{@root}-list"} class="mt-2 divide-y divide-base-content/10">
        <li
          :for={{item, index} <- Enum.with_index(@items)}
          id={"item-type-#{item.id}"}
          class="py-2"
        >
          <div :if={!(@open && @open.id == item.id)} class="flex items-center justify-between gap-3">
            <div class="flex min-w-0 flex-wrap items-center gap-2 text-sm">
              <span class="font-medium">{item.label}</span>
              <code class="text-xs text-base-content/70">{item.name}</code>
              <span
                :if={item.max_items}
                id={"item-type-#{item.id}-max"}
                class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
              >
                {ngettext("at most one", "at most %{count}", item.max_items)}
              </span>
              <span :if={item.help_text} class="text-xs text-base-content/70">{item.help_text}</span>
            </div>
            <div class="flex shrink-0 items-center gap-1">
              <button
                type="button"
                phx-click="item_type_move"
                phx-value-id={item.id}
                phx-value-dir="up"
                disabled={index == 0}
                aria-label={gettext("Move %{label} up", label: item.label)}
                class="btn btn-sm btn-ghost px-1.5"
              >
                <.icon name="hero-chevron-up" class="size-4" />
              </button>
              <button
                type="button"
                phx-click="item_type_move"
                phx-value-id={item.id}
                phx-value-dir="down"
                disabled={index == length(@items) - 1}
                aria-label={gettext("Move %{label} down", label: item.label)}
                class="btn btn-sm btn-ghost px-1.5"
              >
                <.icon name="hero-chevron-down" class="size-4" />
              </button>
              <button
                type="button"
                id={"item-type-#{item.id}-edit"}
                phx-click="item_type_edit"
                phx-value-id={item.id}
                class="btn btn-sm btn-default"
              >
                {gettext("Edit")}
              </button>
              <button
                type="button"
                id={"item-type-#{item.id}-delete"}
                phx-click="item_delete"
                phx-value-id={item.id}
                aria-label={gettext("Delete item type %{label}", label: item.label)}
                class="rounded px-2 py-1 text-xs text-base-content/70 hover:bg-base-200 hover:text-error"
              >
                <.icon name="hero-trash" class="size-4" />
              </button>
            </div>
          </div>
          <.delete_items_confirm
            :if={@ctx.delete_confirm && @ctx.delete_confirm.id == item.id}
            pending={@ctx.delete_confirm}
            definition={item}
            kind={:item_type}
          />
          <.item_type_form
            :if={@open && @open.id == item.id}
            form={@open.form}
            id={"item-type-form-#{item.id}"}
            open={@open}
          />
          <.link_fields_panel
            :if={!(@open && @open.id == item.id)}
            definition={item}
            links={Map.get(@ctx.link_fields, item.id, [])}
            link_form={@ctx.link_form}
            target_types={@ctx.target_types}
            ctx={@ctx}
          />
        </li>
      </ol>
      <p :if={@items == [] and !@open} class="mt-2 text-xs text-base-content/70">
        {gettext("No item types yet — editors can't add anything to this field until you add one.")}
      </p>
      <.item_type_form
        :if={@open && is_nil(@open.id)}
        form={@open.form}
        id={"item-type-form-new-#{@flexible.id}"}
        open={@open}
      />
    </div>
    """
  end

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :open, :map, required: true

  defp item_type_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id={@id}
      phx-change="item_type_validate"
      phx-submit="item_type_save"
      class="mt-2 grid gap-3 rounded-md border border-base-content/10 bg-base-100 p-3 sm:grid-cols-2"
    >
      <.input field={@form[:label]} label={gettext("Label")} placeholder={gettext("Hero")} />
      <.input
        field={@form[:name]}
        label={gettext("Machine name")}
        placeholder="hero"
        hint={
          if @open.id,
            do: gettext("Renaming keeps the items editors already added: they move to the new name."),
            else: gettext("Filled in from the label until you change it.")
        }
      />
      <.input field={@form[:help_text]} label={gettext("Help text")} />
      <.input
        field={@form[:max_items]}
        type="number"
        min="1"
        step="1"
        inputmode="numeric"
        label={gettext("Most items of this kind")}
        placeholder={gettext("No limit")}
        hint={gettext("Per field value. Leave empty for no limit beyond the field's own.")}
      />
      <div class="flex gap-2 sm:col-span-2">
        <.button type="submit" variant="primary">{gettext("Save item type")}</.button>
        <button type="button" phx-click="item_type_cancel" class="btn btn-sm btn-default">
          {gettext("Cancel")}
        </button>
      </div>
    </.form>
    """
  end

  attr :pending, :map, required: true
  attr :definition, :map, required: true
  attr :kind, :atom, required: true, values: [:item_type, :flexible]

  # Asked before an item type or a flexible field is deleted: how many stored
  # items go with it, counted just now. A confirm that finds the number moved
  # shows the new one and asks again (`item_delete_confirm`).
  defp delete_items_confirm(assigns) do
    ~H"""
    <div
      id={"item-delete-#{@definition.id}"}
      role="alertdialog"
      aria-labelledby={"item-delete-#{@definition.id}-title"}
      class="mt-2 space-y-2 rounded-md border border-error/40 bg-error/5 p-3 text-sm"
    >
      <p id={"item-delete-#{@definition.id}-title"} class="font-medium">
        {if @kind == :item_type,
          do: gettext("Delete the %{label} item type?", label: @definition.label),
          else: gettext("Delete the %{label} field?", label: @definition.label)}
      </p>
      <p
        :if={@pending.changed?}
        id={"item-delete-#{@definition.id}-changed"}
        role="alert"
        class="text-warning-ink"
      >
        {gettext(
          "The number of stored items changed since you last looked. Check it and confirm again."
        )}
      </p>
      <p id={"item-delete-#{@definition.id}-count"} data-count={@pending.counted}>
        <%= cond do %>
          <% @pending.counted == :unknown -> %>
            {gettext(
              "The stored items couldn't be counted. Any that exist are removed permanently, and this can't be undone."
            )}
          <% @pending.counted == 0 -> %>
            {gettext("No stored items use it.")}
          <% true -> %>
            {ngettext(
              "1 stored item is removed from your content permanently. This can't be undone.",
              "%{count} stored items are removed from your content permanently. This can't be undone.",
              @pending.counted
            )}
        <% end %>
      </p>
      <div class="flex gap-2">
        <button
          type="button"
          id={"item-delete-#{@definition.id}-confirm"}
          phx-click="item_delete_confirm"
          phx-value-id={@definition.id}
          class="btn btn-sm btn-danger"
        >
          {gettext("Delete")}
        </button>
        <button
          type="button"
          id={"item-delete-#{@definition.id}-cancel"}
          phx-click="item_delete_cancel"
          class="btn btn-sm btn-default"
        >
          {gettext("Cancel")}
        </button>
      </div>
    </div>
    """
  end

  defp retyping?(%{id: id, running?: running?}, id), do: running?
  defp retyping?(_retype, _id), do: false

  attr :retype, :map, required: true
  attr :form_id, :string, required: true
  attr :row_id, :string, required: true

  # A type change that converts stored values (#3881), under the form that asked
  # for it: at work, or asking whether what it would lose may go.
  defp retype_panel(%{retype: %{running?: true}} = assigns) do
    ~H"""
    <div
      id={"retype-#{@retype.id}-running"}
      role="status"
      tabindex="-1"
      phx-mounted={JS.focus()}
      phx-remove={retype_done(@retype.id, @form_id, @row_id)}
      class="mt-3 flex items-start gap-2 rounded-md border border-base-content/20 bg-base-200/40 p-3 text-sm"
    >
      <.icon name="hero-arrow-path" class="mt-0.5 size-4 shrink-0 motion-safe:animate-spin" />
      <div class="space-y-1">
        <p class="font-medium">
          <%= if @retype.formats? do %>
            {gettext("Making %{label} formatted text…", label: @retype.label)}
          <% else %>
            {gettext("Changing the type of %{label}…", label: @retype.label)}
          <% end %>
        </p>
        <p class="text-base-content/70">
          {gettext(
            "Stored values are being converted. This can take minutes on a large site. You can leave this page: the change carries on."
          )}
        </p>
      </div>
    </div>
    """
  end

  defp retype_panel(assigns) do
    assigns =
      assigns
      |> assign(:root, "retype-#{assigns.retype.id}")
      |> assign(:lost, assigns.retype.lost)

    ~H"""
    <div
      id={@root}
      role="alertdialog"
      aria-labelledby={"#{@root}-title"}
      aria-describedby={"#{@root}-counts"}
      phx-mounted={JS.focus(to: "##{@root}-cancel")}
      phx-window-keydown={retype_cancel(@form_id)}
      phx-key="Escape"
      class="mt-3 space-y-3 rounded-md border border-error/40 bg-error/5 p-3 text-sm"
    >
      <p id={"#{@root}-title"} class="flex items-start gap-1.5 font-medium">
        <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0 text-error" />
        <%= if @retype.formats? do %>
          {gettext("Make %{label} formatted text?", label: @retype.label)}
        <% else %>
          {gettext("Change the type of %{label}?", label: @retype.label)}
        <% end %>
      </p>
      <p :if={@retype.changed?} id={"#{@root}-changed"} role="alert" class="text-warning-ink">
        {gettext(
          "The stored values changed since you last looked. Check the numbers and confirm again."
        )}
      </p>
      <div id={"#{@root}-counts"} class="space-y-1">
        <p :if={@lost.removed > 0} id={"#{@root}-removed"}>
          {ngettext(
            "1 value can't be converted and will be removed.",
            "%{count} values can't be converted and will be removed.",
            @lost.removed
          )}
        </p>
        <p :if={@lost.rewritten > 0} id={"#{@root}-rewritten"}>
          {ngettext(
            "1 value will be changed for good: it can't be converted back.",
            "%{count} values will be changed for good: they can't be converted back.",
            @lost.rewritten
          )}
        </p>
        <p id={"#{@root}-documents"}>
          {ngettext("1 document is affected.", "%{count} documents are affected.", @lost.documents)}
          <span :if={@lost.trashed > 0} id={"#{@root}-trashed"}>
            {ngettext(
              "1 of them is in the trash.",
              "%{count} of them are in the trash.",
              @lost.trashed
            )}
          </span>
        </p>
      </div>
      <table :if={@lost.examples != []} id={"#{@root}-examples"} class="w-full table-fixed text-left">
        <caption class="pb-1 text-left text-xs text-base-content/70">
          {gettext("Examples of values that will be changed")}
        </caption>
        <thead class="text-xs text-base-content/70">
          <tr>
            <th scope="col" class="py-1 pr-3 font-medium">{gettext("Now")}</th>
            <th scope="col" class="py-1 font-medium">{gettext("After the change")}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={example <- @lost.examples} class="border-t border-base-content/10 align-top">
            <td class="py-1 pr-3 break-words">{example.from}</td>
            <td class="py-1 break-words">{example.to}</td>
          </tr>
        </tbody>
      </table>
      <p :if={@retype.json_text?} id={"#{@root}-convert"}>
        {gettext(
          "If the text holds lists or rows written as JSON, cancel and copy them into a new field instead, with %{command}.",
          command: "mix kiln.fields.convert"
        )}
      </p>
      <p>
        {gettext(
          "Values saved on a document can still be looked up in its version history; values only in unpublished changes can't. Restoring an older version leaves a removed value out, and says so."
        )}
      </p>
      <p>
        {gettext(
          "The change can take minutes on a large site. Until it is done, saving a document that uses this field may wait or fail. It can be saved again afterwards."
        )}
      </p>
      <div class="flex flex-wrap gap-2">
        <button
          type="button"
          id={"#{@root}-confirm"}
          phx-click="retype_confirm"
          class="btn btn-sm btn-danger"
        >
          {if @retype.formats?,
            do: gettext("Make it formatted"),
            else: gettext("Change the type")}
        </button>
        <button
          type="button"
          id={"#{@root}-cancel"}
          phx-click={retype_cancel(@form_id)}
          class="btn btn-sm btn-default"
        >
          {gettext("Cancel")}
        </button>
      </div>
    </div>
    """
  end

  # Where the focus goes from there, the last one found: to the field's Edit
  # button once saved, to Save where the form is open still, and to the question
  # where one came up.
  defp retype_done(id, form_id, row_id) do
    JS.focus(to: "##{row_id}-edit")
    |> JS.focus(to: "##{form_id} button[type=submit]")
    |> JS.focus(to: "#retype-#{id}-cancel")
  end

  defp retype_cancel(form_id),
    do: JS.push("retype_cancel") |> JS.focus(to: "##{form_id} button[type=submit]")

  attr :form, :any, required: true
  attr :id, :string, required: true
  attr :group?, :boolean, default: false
  attr :open, :map, required: true
  # Every content type of the site, for the "Links to" choice of an item's
  # reference sub-field.
  attr :target_types, :list, default: []
  attr :running?, :boolean, default: false

  defp link_field_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id={@id}
      phx-change="link_validate"
      phx-submit="link_save"
      inert={@running?}
      class="mt-2 grid gap-3 inert:opacity-70 rounded-md border border-base-content/10 bg-base-100 p-3 sm:grid-cols-2"
    >
      <.input
        field={@form[:label]}
        label={gettext("Label")}
        placeholder={if @group?, do: gettext("Unit"), else: gettext("Quantity")}
      />
      <.input
        field={@form[:name]}
        label={gettext("Machine name")}
        placeholder={if @group?, do: "unit", else: "quantity"}
        hint={gettext("Filled in from the label until you change it.")}
      />
      <%!-- An existing flexible sub-field keeps its type (never retyped); its
            hidden twin keeps the type in the post. --%>
      <.input
        field={@form[:field_type]}
        type="select"
        label={gettext("Kind of value")}
        options={@open.type_options}
        disabled={@open.id != nil and flexible?(@form)}
      />
      <input
        :if={@open.id != nil and flexible?(@form)}
        type="hidden"
        name={@form[:field_type].name}
        value="flexible"
      />
      <.input field={@form[:help_text]} label={gettext("Help text")} />
      <%!-- A reference sub-field of an item says which types it links to, and
            nothing else: no cap, no reverse side, no delete rule, no details
            (ADR 0065). --%>
      <.target_types_field
        :if={@open.kind == :item}
        form={@form}
        id={"#{@id}-targets"}
        target_types={@target_types}
      />
      <.options_field form={@form} id={"#{@id}-options"} />
      <.default_field form={@form} />
      <.validation_field form={@form} id={"#{@id}-validation"} nested? />
      <.text_format_field form={@form} id={"#{@id}-format"} />
      <%!-- A row's own editor input (#2673), and a connection's (#3944): the
            cards are those the row can draw (`FieldWidgets.allowed/1`). --%>
      <.widget_field form={@form} id={"#{@id}-widget"} />
      <.item_bounds_fieldset
        :if={@open.kind == :item and flexible?(@form)}
        form={@form}
        id={"#{@id}-bounds"}
      />
      <%!-- Where an item's value is filed. Fixed once the field exists: stored
            items keep the value where it was saved. A flexible field cannot be
            a setting. --%>
      <label
        :if={@open.kind == :item and !flexible?(@form)}
        id={"#{@id}-setting"}
        class="flex items-start gap-2 text-sm sm:col-span-2"
      >
        <%!-- Not for a stored sub-field: its checkbox is disabled and posts
              nothing, so this alone would say that a setting is one no more. --%>
        <input :if={is_nil(@open.id)} type="hidden" name={@form[:item_setting].name} value="false" />
        <input
          type="checkbox"
          name={@form[:item_setting].name}
          value="true"
          checked={@form[:item_setting].value in [true, "true"]}
          disabled={@open.id != nil}
          class="mt-0.5 size-4 rounded border border-base-content/30 accent-primary disabled:cursor-not-allowed disabled:opacity-60"
        />
        <span>
          {gettext("Setting")}
          <span class="block text-xs text-base-content/70">
            {gettext(
              "A value that configures the item — a background, a width, an alignment — rather than content. Settings are stored apart from the content, and a setting is fixed once the field exists."
            )}
          </span>
        </span>
      </label>
      <label class="flex items-center gap-2 self-end text-sm">
        <input type="hidden" name={@form[:required].name} value="false" />
        <input
          type="checkbox"
          name={@form[:required].name}
          value="true"
          checked={@form[:required].value in [true, "true"]}
          class="size-4 rounded border border-base-content/30 accent-primary"
        />
        {cond do
          @open.kind == :item -> gettext("Required on every item")
          @group? -> gettext("Required on every row")
          true -> gettext("Required on every connection")
        end}
      </label>
      <.conditions_field
        :if={@group? and conditions?(@form)}
        id={"#{@id}-conditions"}
        form={@form}
        state={@open.conds}
        siblings={@open.cond_siblings}
        ctx="link"
      />
      <div class="flex gap-2 sm:col-span-2">
        <.button type="submit" variant="primary">
          {if @group?, do: gettext("Save field"), else: gettext("Save detail")}
        </.button>
        <button type="button" phx-click="link_cancel" class="btn btn-sm btn-default">
          {gettext("Cancel")}
        </button>
      </div>
    </.form>
    """
  end

  # Field-level localization (#1327): whether this field's value differs
  # between the locale variants of a document.
  attr :field, Phoenix.HTML.FormField, required: true

  defp localization_input(assigns) do
    ~H"""
    <.input
      field={@field}
      type="select"
      label={gettext("Across locales")}
      options={
        with_newer_option(
          [
            {gettext("Translated per locale"), "localized"},
            {gettext("Shared: one value, set in the default locale"), "shared"},
            {gettext("Inherited when a translation leaves it empty"), "fallback"}
          ],
          @field
        )
      }
      hint={
        gettext(
          "Shared values are copied to every translation when the default-locale version publishes."
        )
      }
    />
    """
  end

  attr :id, :string, required: true
  attr :scope, :string, required: true, doc: "the type's owner, as its checkbox value"
  attr :heading, :string, required: true, doc: "the type's name, for the panel's label"
  attr :names, :list, required: true, doc: "the sections in use, in editor order"
  attr :layouts, :list, required: true, doc: "the type's stored `FieldSection` rows"

  # A type's Sections panel (#2280): how each section in use is laid out in
  # the content editor. Each row saves as its selects change.
  defp section_layouts(assigns) do
    rows =
      for {name, index} <- Enum.with_index(assigns.names) do
        layout =
          Enum.find(assigns.layouts, %{display: :accordion, initially: :auto}, &(&1.name == name))

        # A layout a newer release wrote (#3293) renders as the default, and
        # its "Shown as" select names that, so choosing Accordion is a change.
        %{
          name: name,
          index: index,
          display: FieldSection.display_of(layout),
          initially: FieldSection.initially_of(layout),
          newer?: match?(%KilnCMS.Types.UnknownAtom{}, layout.display)
        }
      end

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <section id={@id} aria-labelledby={"#{@id}-heading"} class="card card-pad space-y-3">
      <div class="space-y-1">
        <h4 id={"#{@id}-heading"} class="flex items-center gap-1 text-sm font-semibold">
          {gettext("Sections of %{type}", type: @heading)}
          <.help_tip
            id={"#{@id}-help"}
            label={gettext("About section layouts")}
            title={gettext("Section layouts")}
            learn_more={docs_url("extending-content.md#if-a-section-layout-does-not-save")}
          >
            {gettext(
              "A section's layout goes with its fields: renaming, moving or deleting a section's last field moves or deletes the layout in the same save. If that fails, the field is not saved either."
            )}
          </.help_tip>
        </h4>
        <p class="text-xs text-base-content/70">
          {gettext(
            "An accordion is a heading editors open and close; a fieldset is always open; tabs show one section at a time, and every tab section of the type joins one tab set at the place of the first. Sections keep the order of their first field."
          )}
        </p>
      </div>
      <ul class="divide-y divide-base-content/10">
        <li
          :for={row <- @rows}
          id={"#{@id}-#{row.index}"}
          data-field-section={row.name}
          class="py-3 first:pt-0 last:pb-0"
        >
          <%!-- Saved on change: recovery on a reconnect would replay this
               page's stale choice over another admin's (#2782). --%>
          <form
            id={"#{@id}-#{row.index}-form"}
            phx-change="section_layout"
            data-writes-at-once
            phx-auto-recover="ignore"
            class="grid items-end gap-3 sm:grid-cols-[minmax(0,1fr)_14rem_14rem]"
          >
            <input type="hidden" name="scope" value={@scope} />
            <input type="hidden" name="name" value={row.name} />
            <p class="self-center font-medium break-words">{row.name}</p>
            <.input
              type="select"
              id={"#{@id}-#{row.index}-display"}
              name="section[display]"
              label={gettext("Shown as")}
              value={if(row.newer?, do: "", else: to_string(row.display))}
              prompt={row.newer? && gettext("From a newer release")}
              options={display_options()}
            />
            <.input
              type="select"
              id={"#{@id}-#{row.index}-initially"}
              name="section[initially]"
              label={gettext("Starts")}
              value={to_string(row.initially)}
              options={initially_options()}
              disabled={row.display != :accordion}
              title={
                row.display != :accordion &&
                  gettext("Only an accordion opens and closes.")
              }
            />
          </form>
        </li>
      </ul>
    </section>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true

  # How much of its section's row the field's input takes in the content
  # editor (`width`). Only on these forms: a link field or a group sub-field
  # sits inside its parent's input and keeps the whole of it.
  defp width_input(assigns) do
    ~H"""
    <.input
      field={@field}
      type="select"
      label={gettext("Width")}
      options={
        with_newer_option(
          [
            {gettext("Full row"), "full"},
            {gettext("Half a row"), "half"},
            {gettext("A third of a row"), "third"}
          ],
          @field
        )
      }
      hint={
        gettext(
          "Narrow fields of the same section sit side by side in the editor; on a small screen each takes the full row."
        )
      }
    />
    """
  end
end
