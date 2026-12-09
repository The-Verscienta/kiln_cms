defmodule KilnCMS.StorableText.Validation do
  @moduledoc """
  Refuses a value Postgres can't store (`KilnCMS.StorableText`): U+0000 or
  invalid UTF-8 in any of the `fields:` named, each an argument or an
  attribute of the action.

  The insert would refuse it too, but as an error that names no field, so a
  form could only answer "something went wrong". Here it is "is invalid" on
  the field. Wired on the newsletter's `:subscribe` (email), the user's
  `:register_with_password` (email) and `:bootstrap_admin` (email and name).
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.StorableText

  @impl true
  def init(opts) do
    case Keyword.get(opts, :fields) do
      [_ | _] -> {:ok, opts}
      _other -> {:error, "fields must be a non-empty list of arguments or attributes"}
    end
  end

  @impl true
  def validate(changeset, opts, _context) do
    opts
    |> Keyword.fetch!(:fields)
    |> Enum.reject(
      &StorableText.storable?(Ash.Changeset.get_argument_or_attribute(changeset, &1))
    )
    |> case do
      [] ->
        :ok

      fields ->
        {:error, Enum.map(fields, &InvalidAttribute.exception(field: &1, message: "is invalid"))}
    end
  end
end
