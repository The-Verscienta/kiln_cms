defmodule KilnCMS.Firing.Places do
  @moduledoc """
  The schema.org `Place` nodes of a document whose custom fields hold opening
  hours (`:business_hours`), each with its `openingHoursSpecification`.

  `openingHoursSpecification` belongs to a place, not to the article or web page
  the document is, so the hours never go on the document's main node. They make
  nodes of their own beside it:

    * the document's own hours are a place named by the document's title;
    * each row of a repeating group, and each item of a flexible field (nested
      ones too), whose fields include hours is a place named by the row itself,
      from its text field called `name`, `title`, `location_name` or `location`
      (the first of those with text).

  An `:address` field beside the hours is the place's `address`.

  ## What is left out

  Search engines act on what a page says of a place, so whatever would be a
  guess is left out rather than stated:

    * a row with no such name, or hours that amount to no opening time (only a
      note, or a value that cannot be read);
    * the hours of a level that has more than one hours field, since nothing
      says which are the place's, and the address of one with more than one
      address field;
    * a field the editor hides (`visible_when`): its stored value may be left
      over from before it was hidden;
    * a private field, and any key no definition declares
      (`KilnCMS.Firing.CustomFields` has dropped them already);
    * every place of a document that is not public, so its page says to an
      entitled reader what it says to a crawler;
    * special dates that are over, yesterday's excepted: the hours name no time
      zone, and it can still be yesterday where the place is. A fired artifact
      drops them when it is next fired.

  Plain `Place` and not `LocalBusiness`, because nothing in the content says the
  place is a business.

  Used by the fired `:json_ld` surface (`KilnCMS.Firing.Engine`) and by the
  JSON-LD of Kiln's own pages (`KilnCMSWeb.StructuredData`), so the two cannot
  disagree.
  """
  alias KilnCMS.CMS.Computed
  alias KilnCMS.CMS.Conditions
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldTypes.BusinessHours.OpeningHours
  alias KilnCMS.Firing.CustomFields

  @name_fields ~w(name title location_name location)
  @max_places 100

  @doc "The most places one document names."
  @spec max_places() :: pos_integer()
  def max_places, do: @max_places

  @doc """
  The places of a document, reading its custom fields the way firing does.

  Returns `[]` without resolving a value when its type has no hours field, the
  common case, which costs one definitions read.
  """
  @spec for_document(struct()) :: [map()]
  def for_document(document) do
    if Enum.any?(CustomFields.definitions(document), &hours?/1),
      do: document |> CustomFields.resolve() |> nodes(document, Computed.Context.today()),
      else: []
  end

  @doc """
  The places in already-resolved custom fields (`CustomFields.resolve/3`), as of
  `today`, at most `max_places/0`.
  """
  @spec nodes(CustomFields.t(), struct(), Date.t()) :: [map()]
  def nodes(%{values: values, definitions: definitions}, document, today) do
    if public?(document) and Enum.any?(definitions, &hours?/1) do
      from = Date.add(today, -1)
      visible = visible(definitions, values)

      (place(visible, values, Map.get(document, :title), from) ++
         Enum.flat_map(visible, &nested(&1, Map.get(values, &1.name), from, 1)))
      |> Enum.take(@max_places)
    else
      []
    end
  end

  defp public?(document), do: Map.get(document, :audience) in [nil, :public]

  # Whether a field is hours, or holds them in its rows or items.
  defp hours?(definition), do: hours?(definition, 1)

  defp hours?(%{field_type: :business_hours}, _depth), do: true

  defp hours?(%{field_type: :group} = definition, depth),
    do: definition |> FieldDefinition.group_fields() |> Enum.any?(&hours?(&1, depth))

  defp hours?(%{field_type: :flexible} = definition, depth) do
    depth <= FieldDefinition.max_flexible_depth() and
      Enum.any?(FieldDefinition.item_types(definition), fn type ->
        type |> FieldDefinition.group_fields() |> Enum.any?(&hours?(&1, depth + 1))
      end)
  end

  defp hours?(_definition, _depth), do: false

  defp nested(%{field_type: :group} = definition, value, from, depth) do
    fields = FieldDefinition.group_fields(definition)
    Enum.flat_map(rows(value), &row(fields, &1, from, depth))
  end

  defp nested(%{field_type: :flexible} = definition, value, from, depth) do
    if depth <= FieldDefinition.max_flexible_depth() do
      types = Map.new(FieldDefinition.item_types(definition), &{&1.name, &1})

      for %{"_type" => type} = item <- rows(value),
          %{} = type <- [Map.get(types, type)],
          node <- row(FieldDefinition.group_fields(type), item, from, depth + 1),
          do: node
    else
      []
    end
  end

  defp nested(_definition, _value, _from, _depth), do: []

  defp rows(%{} = row), do: [row]
  defp rows(rows) when is_list(rows), do: Enum.filter(rows, &is_map/1)
  defp rows(_other), do: []

  # An item's rules read its settings beside its content; the settings
  # themselves are presentation, and say nothing of the place.
  defp row(fields, row, from, depth) do
    settings = if is_map(row["_settings"]), do: row["_settings"], else: %{}

    visible =
      fields |> visible(Map.merge(row, settings)) |> Enum.reject(&Map.get(&1, :item_setting))

    place(visible, row, row_name(visible, row), from) ++
      Enum.flat_map(visible, &nested(&1, Map.get(row, &1.name), from, depth))
  end

  defp row_name(fields, row) do
    names = for %{field_type: :string, name: name} <- fields, name in @name_fields, do: name

    @name_fields
    |> Enum.filter(&(&1 in names))
    |> Enum.find_value(&text(Map.get(row, &1)))
  end

  # `private` again, though the resolved values lack such a field: this is the
  # one place that must not depend on that.
  defp visible(definitions, values) do
    state = Conditions.effective(definitions, values)

    definitions
    |> Enum.reject(&(Map.get(&1, :private) == true or state[&1.name].hidden?))
    |> Enum.sort_by(&{&1.position, &1.name})
  end

  defp place(fields, values, name, from) do
    with name when is_binary(name) <- text(name),
         [_ | _] = hours <-
           fields |> only(:business_hours, values) |> OpeningHours.specifications(from) do
      [
        %{"@type" => "Place", "name" => name, "openingHoursSpecification" => hours}
        |> put_address(only(fields, :address, values))
      ]
    else
      _unnamed_or_no_hours -> []
    end
  end

  # The value of a level's one field of `type`. Two such fields, even with one
  # empty, leave it unsaid which is the place's.
  defp only(fields, type, values) do
    case Enum.filter(fields, &(&1.field_type == type)) do
      [%{name: name}] -> Map.get(values, name)
      _none_or_several -> nil
    end
  end

  defp put_address(place, %{} = address) do
    street =
      ~w(address_line1 address_line2)
      |> Enum.map(&text(address[&1]))
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    parts =
      for {property, value} <- [
            {"streetAddress", street},
            {"addressLocality", address["locality"]},
            {"addressRegion", address["administrative_area"]},
            {"postalCode", address["postal_code"]},
            {"addressCountry", address["country"]}
          ],
          text = text(value),
          into: %{},
          do: {property, text}

    if parts == %{},
      do: place,
      else: Map.put(place, "address", Map.put(parts, "@type", "PostalAddress"))
  end

  defp put_address(place, _none), do: place

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp text(_value), do: nil
end
