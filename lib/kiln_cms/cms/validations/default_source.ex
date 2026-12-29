defmodule KilnCMS.CMS.Validations.DefaultSource do
  @moduledoc """
  A `:copy_of` dynamic default (#2286) must name a field it can copy:

    * a sibling in the same scope (the same content type or dynamic type);
    * not the field itself, and not a field that itself copies (one hop, so
      there is no loop to detect);
    * of the same type, and a plain single-valued one
      (`KilnCMS.CMS.DynamicDefaults.copy_types/0`);
    * not private unless this field is too — nothing copies a private value
      somewhere public.

  The last rule is guarded from the other side too: a field can't be made
  private, or be a private field given a name, while a public field copies the
  field of that name. A field import (`KilnCMS.CMS.FieldSync`) asks this of its
  end result instead of each write. `DynamicDefaults` holds the rule once more
  when a record is created.

  Every other source needs nothing here: `Changes.ClearDefaultSource` drops one
  the field's type cannot take.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.CMS.DynamicDefaults
  alias KilnCMS.CMS.Validations.FieldCondition

  @impl true
  def validate(changeset, _opts, _context) do
    with :ok <- check_own(changeset), do: check_copies(changeset)
  end

  defp check_own(changeset) do
    if Ash.Changeset.get_attribute(changeset, :default_source) == :copy_of do
      check(changeset, Ash.Changeset.get_attribute(changeset, :default_field))
    else
      :ok
    end
  end

  # Asked of the name this write leaves the field with. A save that renames it
  # and turns it private cuts a public copy loose: the default keeps the old
  # name and copies nothing (`Changes.RenameFieldReferences`). A new field, or a
  # renamed one, may take a name that such a default still holds.
  defp check_copies(%{context: %{private_copies: :deferred}}), do: :ok

  defp check_copies(changeset) do
    name = Ash.Changeset.get_attribute(changeset, :name)

    with field when not is_nil(field) <- exposing(changeset),
         [_ | _] = copies <- public_copies(changeset, name, changeset.to_tenant) do
      {:error, InvalidAttribute.exception(field: field, message: copied_message(copies))}
    else
      _none -> :ok
    end
  end

  # The attribute by which this write would leave a private field to be copied,
  # if any. Another edit of a field that is private already still saves.
  defp exposing(%{action_type: type, data: stored} = changeset) do
    cond do
      Ash.Changeset.get_attribute(changeset, :private) != true -> nil
      type == :create or stored.private != true -> :private
      Ash.Changeset.get_attribute(changeset, :name) != stored.name -> :name
      true -> nil
    end
  end

  @doc """
  The public fields beside `field` (a record or a changeset) whose default
  copies the field called `name`.
  """
  @spec public_copies(Ash.Changeset.t() | map(), String.t(), term()) :: [struct()]
  def public_copies(field, name, tenant) do
    field
    |> FieldCondition.siblings(tenant)
    |> Enum.filter(
      &(&1.default_source == :copy_of and &1.default_field == name and not &1.private)
    )
  end

  @doc "Why a private field that `copies` copy is refused."
  @spec copied_message([struct()]) :: String.t()
  def copied_message(copies) do
    gettext(
      "is private, and the public field %{fields} copies it as its default; change that default first",
      fields: Enum.map_join(copies, ", ", & &1.label)
    )
  end

  defp check(_changeset, source) when source in [nil, ""],
    do: error(gettext("needs the field to copy"))

  defp check(changeset, source) do
    self = Ash.Changeset.get_attribute(changeset, :name)

    if source == self do
      error(gettext("can't copy the field itself"))
    else
      target =
        changeset
        |> FieldCondition.siblings(changeset.to_tenant)
        |> Enum.find(&(&1.name == source))

      problem(changeset, source, target)
    end
  end

  defp problem(_changeset, source, nil),
    do: error(gettext("%{field} is not a field beside this one", field: source))

  defp problem(changeset, source, target) do
    type = Ash.Changeset.get_attribute(changeset, :field_type)
    private? = Ash.Changeset.get_attribute(changeset, :private) == true

    cond do
      target.field_type != type or target.multiple ->
        error(gettext("%{field} is not a single %{type} field", field: source, type: type))

      target.field_type not in DynamicDefaults.copy_types() ->
        error(gettext("%{field} has no simple value to copy", field: source))

      DynamicDefaults.dynamic?(target) and target.default_source == :copy_of ->
        error(gettext("%{field} itself copies another field", field: source))

      target.private and not private? ->
        error(gettext("%{field} is private; a public field can't copy it", field: source))

      true ->
        :ok
    end
  end

  defp error(message),
    do: {:error, InvalidAttribute.exception(field: :default_field, message: message)}
end
