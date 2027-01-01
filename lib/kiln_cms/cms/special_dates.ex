defmodule KilnCMS.CMS.SpecialDates do
  @moduledoc """
  One special date, such as a public holiday, put into many business hours at
  once: those of one record (`add/4`, which the content editor runs on its open
  form) or of a record chosen in the content list (`add_to_record/4`).

  A **place** is one business hours value: a field of the record, a sub-field
  of a repeating group's row, or one of a flexible field's item, at any depth.
  Each is named for a person by the row it is in ("Locations: Leeds"). One the
  editor does not show, because its `visible_when` rule does not hold, is not a
  place here.

  Each place answers for itself: one that already has the date, is full, gives
  no hours or is not the actor's to change is left as it is and said so, and the
  others get the date (`KilnCMS.CMS.FieldTypes.BusinessHours.put_special/3`).

  Core internals, not part of the overlay contract.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.Conditions
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.CustomFieldRegistry
  alias KilnCMS.CMS.EditorSave
  alias KilnCMS.CMS.FieldAccess
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.I18n.FieldLocalization
  alias KilnCMS.I18n.SharedFields

  @stored {__MODULE__, :stored}

  @name_fields ~w(name title location_name location)

  @typedoc """
  One business hours value. `key` addresses it in the map it was found in, and
  `path` is what a field grant names it by (`KilnCMS.CMS.FieldAccess`). `label`
  is the top-level field's label; `name` is the row's own, or nil; `position`
  the row's place from 1, or nil outside a list; `part` the sub-field's label
  where its row has several hours.
  """
  @type place :: %{
          key: String.t(),
          field: String.t(),
          path: [String.t()],
          label: String.t(),
          name: String.t() | nil,
          position: pos_integer() | nil,
          part: String.t() | nil,
          hours?: boolean()
        }

  @typedoc """
  What happened at a place. `:not_allowed` is outside the actor's field grant,
  `:shared` a translation's copy of a field its source locale owns.
  """
  @type outcome ::
          :added | :replaced | :present | :full | :no_hours | :not_allowed | :shared

  @typedoc "`was` is the entry the place had for the date before, or nil."
  @type result :: %{place: place(), outcome: outcome(), was: map() | nil}

  @doc "Whether any of `definitions` holds business hours, in a row or an item too."
  @spec hours?([map()]) :: boolean()
  def hours?(definitions) do
    Enum.any?(definitions, fn
      %{field_type: :business_hours} -> true
      %{field_type: :group} = group -> group |> FieldDefinition.group_fields() |> hours?()
      %{field_type: :flexible} = field -> field |> FieldDefinition.item_types() |> hours?()
      _other -> false
    end)
  end

  @doc "`hours?/1` for a content type, named as `ContentTypes` lists it."
  @spec kind_has_hours?(String.t(), term()) :: boolean()
  def kind_has_hours?(kind, tenant) do
    case ContentTypes.get(kind, tenant) do
      nil -> false
      %{source: :dynamic, type: type} -> hours?(CustomFieldRegistry.for_type_name(type, tenant))
      %{type: type} -> hours?(CustomFieldRegistry.for_type(type, tenant))
    end
  end

  @doc "The places in `custom_fields`, in the order `definitions` has them."
  @spec places(map(), [map()]) :: [place()]
  def places(custom_fields, definitions) do
    {_same, places} =
      walk(custom_fields, definitions, fn place, value, places ->
        {value, [place | places]}
      end)

    places
  end

  @doc """
  `custom_fields` with `entry` (from `BusinessHours.cast_special/1`) at its
  places, and what happened at each.

    * `:only` — the keys of the places to change; every place when left out.
    * `:replace?` — put `entry` over one a place has for the same date.
    * `:refuse` — given a place that would change, why it may not
      (`:not_allowed`, `:shared`), or nil.
  """
  @spec add(map(), [map()], map(), keyword()) :: {map(), [result()]}
  def add(custom_fields, definitions, entry, opts \\ []) do
    only = Keyword.get(opts, :only, :all)
    replace? = Keyword.get(opts, :replace?, false)
    refuse = Keyword.get(opts, :refuse, fn _place -> nil end)

    walk(custom_fields, definitions, fn place, value, results ->
      if only == :all or place.key in only,
        do: put(place, value, results, {entry, replace?, refuse}),
        else: {value, results}
    end)
  end

  defp put(place, value, results, {entry, _replace?, _refuse} = how) do
    was = BusinessHours.special_on(value, entry["date"])
    {value, outcome} = try_put(place, value, how)
    {value, [%{place: place, outcome: outcome, was: was} | results]}
  end

  @doc """
  Undoes `add/4`: `custom_fields` as they were at the places `results` says it
  changed, and everything else as it is now. `:error`, and nothing is undone,
  when one of them no longer has `entry`, or is no longer where it was: a row
  is known by its position, and another may have taken it.
  """
  @spec take_out(map(), [map()], map(), [result()]) :: {:ok, map()} | :error
  def take_out(custom_fields, definitions, entry, results) do
    was = for %{outcome: outcome} = result <- results, changed?(outcome), do: result
    was = Map.new(was, &{Map.delete(&1.place, :hours?), &1.was})

    {fields, undone} =
      walk(custom_fields, definitions, fn place, value, undone ->
        with {:ok, before} <- Map.fetch(was, Map.delete(place, :hours?)),
             {:ok, value} <- BusinessHours.take_special(value, entry, before) do
          {value, [place.key | undone]}
        else
          :error -> {value, undone}
        end
      end)

    if length(undone) == map_size(was), do: {:ok, fields}, else: :error
  end

  @doc "Whether `outcome` means the place has, or would have, the new entry."
  @spec changed?(outcome()) :: boolean()
  def changed?(outcome), do: outcome in [:added, :replaced]

  defp try_put(place, value, {entry, replace?, refuse}) do
    with {:ok, outcome, changed} <- BusinessHours.put_special(value, entry, replace?),
         nil <- refuse.(place) do
      {changed, outcome}
    else
      {:error, reason} -> {value, reason}
      reason -> {value, reason}
    end
  end

  # ── One record ─────────────────────────────────────────────────────────────

  @typedoc """
  What happened to a record: written (`:saved`, or `:held` in a live document's
  working copy), `:unchanged` because no place took the date, `:refused` with
  nothing written, or `:gone`. `:ready` is a preview of one that would be
  written. `version` is the record's lock version: as read for a preview, as
  written otherwise. `record` is what the write gave back, if it did.
  """
  @type record_result :: %{
          kind: String.t(),
          id: String.t(),
          title: String.t() | nil,
          status: :ready | :saved | :held | :unchanged | :refused | :gone,
          reason: EditorSave.refusal() | :unreadable | nil,
          record: struct() | nil,
          version: integer() | nil,
          places: [result()]
        }

  @doc """
  Adds `entry` to every place of the record `id` of type `kind`, as the actor
  and through the writes the content editor's Save makes (`EditorSave`).

  Nothing of a record's working copy is in the answer for someone who may not
  write it. When the actor's membership can't be read, that is the answer
  (`:unreadable`), not a raise: a run over many records goes on, and tells what
  it did.

  It starts from what the editor shows: the working copy of a live document
  with unpublished changes. Only the fields that changed are sent. Takes
  `:actor`, `:tenant` and `:replace?`, and:

    * `:preview?` — say what it would do, and write nothing.
    * `:version` — refuse the record (`:stale`) when it is no longer at this
      lock version, the one a preview was made of.
  """
  @spec add_to_record(String.t(), String.t(), map(), keyword()) :: record_result()
  def add_to_record(kind, id, entry, opts) do
    with_record(kind, id, opts, fn descriptor, record, result ->
      view = WorkingCopy.view(record)
      fields = view.custom_fields || %{}
      definitions = definitions(record)
      actor = Keyword.fetch!(opts, :actor)

      {changed, places} =
        add(fields, definitions, entry,
          replace?: Keyword.get(opts, :replace?, false),
          refuse: refusal(record, definitions, actor)
        )

      result = %{result | title: view.title, places: places}

      case changes(changed, fields) do
        none when none == %{} -> Map.put(result, :status, :unchanged)
        changes -> write(changes, descriptor, record, opts, result)
      end
    end)
  end

  @doc """
  Undoes what `add_to_record/4` wrote, as `written` tells it: each place it
  changed gets back the entry it had for the date, or none. Through the same
  writes, with the same answers, and only while the record is as that write
  left it: one that changed since is refused (`:stale`). Takes `:actor` and
  `:tenant`.

  On a live record with no other unpublished change, that leaves none.
  """
  @spec undo_in_record(record_result(), map(), keyword()) :: record_result()
  def undo_in_record(%{kind: kind, id: id, version: version} = written, entry, opts) do
    with_record(kind, id, Keyword.put(opts, :version, version), fn descriptor, record, result ->
      view = WorkingCopy.view(record)
      fields = view.custom_fields || %{}
      result = %{result | title: view.title, places: written.places}

      case take_out(fields, definitions(record), entry, written.places) do
        {:ok, before} -> before |> changes(fields) |> write(descriptor, record, opts, result)
        :error -> saved({:error, :stale}, result)
      end
    end)
  end

  # Runs `fun` on the record, if the actor may write it and it is the version
  # asked for, and answers why not otherwise.
  defp with_record(kind, id, opts, fun) do
    actor = Keyword.fetch!(opts, :actor)
    tenant = Keyword.fetch!(opts, :tenant)
    result = blank(kind, id)

    with %{} = descriptor <- ContentTypes.get(kind, tenant),
         {:ok, record} <- ContentTypes.get_record(descriptor, id, actor: actor, tenant: tenant) do
      result = %{result | title: record.title, version: record.lock_version}

      cond do
        not ContentTypes.can_write?(descriptor, record, actor, tenant: tenant) ->
          saved({:error, :forbidden}, result)

        Keyword.get(opts, :version, record.lock_version) != record.lock_version ->
          saved({:error, :stale}, result)

        true ->
          fun.(descriptor, record, result)
      end
    else
      nil -> Map.put(result, :status, :gone)
      {:error, error} -> unread(error, result)
    end
  rescue
    error ->
      if Scoping.lookup_error?(error),
        do: unreadable(blank(kind, id)),
        else: reraise(error, __STACKTRACE__)
  end

  defp blank(kind, id) do
    %{
      kind: kind,
      id: id,
      title: nil,
      status: :refused,
      reason: nil,
      record: nil,
      version: nil,
      places: []
    }
  end

  defp changes(changed, fields),
    do: Map.reject(changed, fn {name, value} -> value == fields[name] end)

  # An id that is not one, and a record the actor may not read, are as gone as a
  # deleted one. A read that failed says nothing about the record.
  defp unread(%kind{} = error, result)
       when kind in [Ash.Error.Invalid, Ash.Error.Forbidden] do
    Scoping.raise_unreadable(error)
    Map.put(result, :status, :gone)
  end

  defp unread(_error, result), do: unreadable(result)

  defp unreadable(result), do: Map.merge(result, %{status: :refused, reason: :unreadable})

  defp write(changes, descriptor, record, opts, result) do
    if opts[:preview?] do
      Map.put(result, :status, :ready)
    else
      save(changes, descriptor, record, opts[:actor], result)
    end
  end

  # A membership that can't be read after the row is stored raises, and what was
  # stored is still told: the person would look for a date that is there, and
  # could not undo it.
  defp save(changes, descriptor, record, actor, result) do
    Process.delete(@stored)
    note = fn version, how -> Process.put(@stored, {version, how}) end

    try do
      descriptor
      |> EditorSave.save(record, %{"custom_fields" => changes}, actor, on_stored: note)
      |> saved(result)
    rescue
      error ->
        case Process.get(@stored) do
          {version, how} when is_exception(error) ->
            unless Scoping.lookup_error?(error), do: reraise(error, __STACKTRACE__)
            Map.merge(result, %{status: how, version: version})

          nil ->
            reraise(error, __STACKTRACE__)
        end
    after
      Process.delete(@stored)
    end
  end

  defp saved({:ok, record, how}, result),
    do: Map.merge(result, %{status: how, record: record, version: record.lock_version})

  defp saved({:error, reason}, result) do
    if is_list(reason), do: Enum.each(reason, &Scoping.raise_unreadable/1)
    Map.merge(result, %{status: :refused, reason: reason})
  end

  # None is private: Kiln refuses that for business hours, groups and flexible
  # fields, so nothing here names a field hidden from the actor.
  defp definitions(%resource{} = record) do
    resource
    |> ApplyCustomFields.definitions(Map.get(record, :type_definition_id), record.org_id)
    |> Enum.filter(&FieldDefinition.top_level?/1)
  end

  # Asked ahead of the write, which judges the same things again: one place the
  # actor may not change would otherwise refuse the record's others with it.
  defp refusal(record, definitions, actor) do
    grant = grant(record, actor)
    shared = shared(record, definitions)

    fn place ->
      cond do
        place.field in shared -> :shared
        not FieldAccess.writable?(grant, place.path) -> :not_allowed
        true -> nil
      end
    end
  end

  defp grant(record, actor) do
    org_id = Accounts.org_id(record.org_id)

    if is_map(actor) and Scoping.effective_tier(actor, org_id) == :editor,
      do: Scoping.field_grant(actor, org_id, ContentTypes.grant_key(record))
  end

  # The fields a translation has from its source variant. With no source,
  # nothing overwrites them and they are its own.
  defp shared(record, definitions) do
    names = for %{localization: :shared, name: name} <- definitions, do: name

    if names == [] or FieldLocalization.source?(record) or is_nil(SharedFields.source(record)),
      do: [],
      else: names
  end

  # ── Finding the places ─────────────────────────────────────────────────────

  # Runs `fun` on each place with its value and what it has gathered, newest
  # first, and puts back the value it answers.
  defp walk(custom_fields, definitions, fun) do
    at = %{key: [], path: [], field: nil, label: nil, name: nil, position: nil}
    {custom_fields, gathered} = row(custom_fields, definitions, at, [], fun)
    {custom_fields, Enum.reverse(gathered)}
  end

  defp row(%{} = row, definitions, at, acc, fun) when not is_struct(row) do
    settings = settings(row)
    shown = shown(definitions, Map.merge(row, settings))
    several? = Enum.count(shown, &(&1.field_type == :business_hours)) > 1

    Enum.reduce(shown, {row, acc}, fn definition, {row, acc} ->
      setting? = Map.get(definition, :item_setting) == true
      holder = if setting?, do: settings(row), else: row
      value = Map.get(holder, definition.name)

      {changed, acc} = field(definition, value, step(at, definition, several?), acc, fun)

      cond do
        changed == value -> {row, acc}
        setting? -> {Map.put(row, "_settings", Map.put(holder, definition.name, changed)), acc}
        true -> {Map.put(row, definition.name, changed), acc}
      end
    end)
  end

  defp row(other, _definitions, _at, acc, _fun), do: {other, acc}

  defp settings(%{"_settings" => %{} = settings}) when not is_struct(settings), do: settings
  defp settings(_row), do: %{}

  defp shown(definitions, values) do
    state = Conditions.effective(definitions, values)
    Enum.reject(definitions, &state[&1.name].hidden?)
  end

  # Into a field: a top-level one names the place, a sub-field adds to it.
  defp step(%{field: nil} = at, %{name: name, label: label}, _several?),
    do: Map.merge(at, %{key: [name], path: [name], field: name, label: label, part: nil})

  defp step(at, %{name: name, label: label}, several?) do
    %{
      at
      | key: [name | at.key],
        # A grant reaches one level down: a group's sub-field, or an item type.
        path: if(length(at.path) == 1, do: at.path ++ [name], else: at.path),
        part: if(several?, do: label)
    }
  end

  defp field(%{field_type: :business_hours}, value, at, acc, fun)
       when is_nil(value) or value == "" or (is_map(value) and not is_struct(value)) do
    place =
      at
      |> Map.put(:key, at.key |> Enum.reverse() |> Enum.join("/"))
      |> Map.put(:hours?, not BusinessHours.no_hours?(value))

    fun.(place, value, acc)
  end

  defp field(%{field_type: :group} = group, value, at, acc, fun) do
    subs = FieldDefinition.group_fields(group)

    in_rows(value, acc, fn row, index, acc ->
      row(row, subs, enter(at, row, subs, index, to_string(index || "")), acc, fun)
    end)
  end

  defp field(%{field_type: :flexible} = definition, items, at, acc, fun) when is_list(items) do
    types = Map.new(FieldDefinition.item_types(definition), &{&1.name, &1})

    in_rows(items, acc, fn item, index, acc ->
      item(item, is_map(item) && types[item["_type"]], at, index, {acc, fun})
    end)
  end

  defp field(_definition, value, _at, acc, _fun), do: {value, acc}

  defp item(item, %{} = type, at, index, {acc, fun}) do
    subs = FieldDefinition.group_fields(type)
    at = enter(at, item, subs, index, item["_id"] || to_string(index))
    at = if length(at.path) == 1, do: %{at | path: at.path ++ [type.name]}, else: at
    row(item, subs, at, acc, fun)
  end

  defp item(item, _unknown_type, _at, _index, {acc, _fun}), do: {item, acc}

  defp in_rows(rows, acc, fun) when is_list(rows) do
    rows
    |> Enum.with_index()
    |> Enum.map_reduce(acc, fn {row, index}, acc -> fun.(row, index, acc) end)
  end

  defp in_rows(row, acc, fun), do: fun.(row, nil, acc)

  # Into a row or an item. One inside another keeps the outer name until it has
  # its own.
  defp enter(at, row, subs, index, key) do
    %{
      at
      | key: [key | at.key],
        name: row_name(row, subs) || at.name,
        position: if(index, do: index + 1)
    }
  end

  # What the published page calls a place (`KilnCMS.Firing.Places`), else the
  # row's first line of text.
  defp row_name(%{} = row, subs) do
    strings = for %{field_type: :string, name: name} <- subs, do: name

    (Enum.filter(@name_fields, &(&1 in strings)) ++ strings)
    |> Enum.find_value(fn name ->
      with text when is_binary(text) <- Map.get(row, name),
           text when text != "" <- String.trim(text),
           do: text,
           else: (_blank -> nil)
    end)
  end

  defp row_name(_row, _subs), do: nil
end
