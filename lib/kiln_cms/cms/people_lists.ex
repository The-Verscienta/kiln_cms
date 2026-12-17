defmodule KilnCMS.CMS.PeopleLists do
  @moduledoc """
  A `:user` custom field that holds **several people** (#2681): `multiple`
  on a `:user` field, bounded by `min_items`/`max_items` like any list.

  It is its own branch rather than one of `KilnCMS.CMS.ScalarLists`: a
  person is an account id checked against the writing site's roster, not a
  value a type's `cast/2` can judge, and the field is always private
  (`KilnCMS.CMS.Changes.PrivateUserField`).

  The stored value is an ordered list of account ids:

    * each id the write **adds** must name one of the site's people, as a
      single `:user` field's id must (an admin, or a member with any role,
      `KilnCMS.Accounts.Scoping.users_with_tier/2`);
    * an id the field already held is **kept** even when that person has
      left the site since — removing someone from the site does not rewrite
      every record that names them — and the editor and the content list show
      it as "Unavailable" (`label/2`);
    * a person named twice is kept once, where they first appear.

  Like every list it is record-level only, takes the `has`/`has_all`/
  `has_none`/`count` filters (`KilnCMS.CMS.Preparations.CustomFieldQuery.Lists`)
  and is never sortable. Being private, it is masked by name for every reader
  below editor and refused as an unknown field in their filters.
  """

  use Gettext, backend: KilnCMSWeb.Gettext

  @doc "Whether `definition` is a `:user` field holding a list of people."
  @spec list?(map()) :: boolean()
  def list?(%{field_type: :user, multiple: true}), do: true
  def list?(_definition), do: false

  @doc """
  The ids a stored value names, in order: a list as it is, a value stored
  while the field held one person as a one-item list, nothing as `[]`.
  """
  @spec ids(term()) :: [String.t()]
  def ids(value) when is_list(value), do: value |> Enum.filter(&id?/1) |> Enum.uniq()
  def ids(value), do: if(id?(value), do: [value], else: [])

  defp id?(value), do: is_binary(value) and String.trim(value) != ""

  @doc """
  What to call the person `id` given the site's `people` (`{label, id}`
  pairs, `KilnCMSWeb.ContentEditor.Shared.site_people/2`): their label, or
  "Unavailable" for someone no longer on the site.
  """
  @spec label(String.t(), [{String.t(), String.t()}]) :: String.t()
  def label(id, people) do
    Enum.find_value(people, unavailable(), fn {label, person} -> if person == id, do: label end)
  end

  @doc "The label of a person who is no longer on the site."
  @spec unavailable() :: String.t()
  def unavailable, do: gettext("Unavailable")
end
