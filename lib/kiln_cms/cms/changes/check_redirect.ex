defmodule KilnCMS.CMS.Changes.CheckRedirect do
  @moduledoc """
  The rules a `CMS.Redirect` row must meet, whoever writes it: the editor's
  `/editor/redirects` form, the JSON:API (`POST /api/json/redirects`), the
  GraphQL `createRedirect` mutation, the slug-change hook and the importer.

  **The path** is trimmed and loses its trailing slashes (`/old/` and `/old`
  are one URL to delivery). It must start with `/`, may not be the site root,
  and may not carry a query string or fragment, which a request's path never
  contains, so such a row could never match.

  **The locale** sent as `null` takes the default, as if it were left out.

  **The target** must be a content type this site knows (`target_type`, its
  public name) and a record of that type in the same site (`target_id`), in
  any workflow state: a redirect at a draft simply starts resolving once the
  draft publishes. A redirect may not point at the address it sits on.

  The target lookup runs in a `before_action`, after authorization, so a caller
  who may not create redirects learns nothing about which ids exist. It reads
  with `authorize?: false`, scoped to the changeset's tenant: the only callers
  who get this far are admins and the system actor, and the read selects only
  the target's address.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Slugs

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> default_locale()
    |> normalize_path()
    |> Ash.Changeset.before_action(&check_target/1)
  end

  # An explicit `null` (generated API clients send unset optional fields that
  # way) means the same as leaving `locale` out: the attribute's default.
  # Ash would otherwise take the nil over the default and call it missing.
  defp default_locale(changeset) do
    case Ash.Changeset.get_attribute(changeset, :locale) do
      nil ->
        default = Ash.Resource.Info.attribute(changeset.resource, :locale).default
        Ash.Changeset.force_change_attribute(changeset, :locale, default)

      _ ->
        changeset
    end
  end

  defp normalize_path(changeset) do
    case Ash.Changeset.get_attribute(changeset, :path) do
      path when is_binary(path) ->
        path = path |> String.trim() |> trim_trailing_slashes()

        case path_error(path) do
          nil -> Ash.Changeset.force_change_attribute(changeset, :path, path)
          message -> Ash.Changeset.add_error(changeset, field: :path, message: message)
        end

      # Missing: `allow_nil? false` names it.
      _ ->
        changeset
    end
  end

  # Keeps a lone "/" so the root reads as the root, not as a missing path.
  defp trim_trailing_slashes("/" <> _ = path) do
    case String.trim_trailing(path, "/") do
      "" -> "/"
      trimmed -> trimmed
    end
  end

  defp trim_trailing_slashes(path), do: path

  defp path_error(""), do: nil
  defp path_error("/"), do: "cannot be the site root"
  defp path_error("/" <> rest), do: if(String.contains?(rest, ["?", "#"]), do: query_error())
  defp path_error(_), do: "must start with /"

  defp query_error, do: "must be a path only, without a query string or fragment"

  defp check_target(changeset) do
    tenant = changeset.tenant
    type = Ash.Changeset.get_attribute(changeset, :target_type)
    id = Ash.Changeset.get_attribute(changeset, :target_id)
    path = Ash.Changeset.get_attribute(changeset, :path)

    with {:type, %{} = ct} <- {:type, ContentTypes.get(type, tenant)},
         {:record, %{} = record} <- {:record, fetch(ct, id, tenant)},
         {:self, false} <- {:self, Slugs.public_path_for(ct, record) == path} do
      changeset
    else
      {:type, nil} ->
        Ash.Changeset.add_error(changeset,
          field: :target_type,
          message: "is not a content type of this site"
        )

      {:record, nil} ->
        Ash.Changeset.add_error(changeset,
          field: :target_id,
          message: "does not match a record of that type"
        )

      {:self, true} ->
        Ash.Changeset.add_error(changeset,
          field: :path,
          message: "is already the target's own address"
        )
    end
  end

  defp fetch(_ct, nil, _tenant), do: nil

  defp fetch(ct, id, tenant) do
    query =
      Slugs.storage_resource(ct)
      |> Ash.Query.filter(id == ^id)
      |> Ash.Query.select([:id, :slug, :path_alias])

    query =
      case ct do
        %{source: :dynamic, definition: definition} ->
          Ash.Query.filter(query, type_definition_id == ^definition.id)

        _compiled ->
          query
      end

    # authorize?: false — runs after the create's own policy admitted an admin
    # or the system actor; tenant-scoped, and selects only the address.
    case Ash.read_one(query, authorize?: false, tenant: tenant) do
      {:ok, record} -> record
      {:error, _} -> nil
    end
  end
end
