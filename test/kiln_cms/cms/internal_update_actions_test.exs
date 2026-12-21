defmodule KilnCMS.CMS.InternalUpdateActionsTest do
  @moduledoc """
  What the content resources' internal update actions take, and from whom.

  An update action without an `accept` of its own inherits `default_accept`,
  the whole content input, with none of the checks `:update` carries. So the
  actions that may take the takedown fields are named here, and a new one that
  inherits them fails until it says `accept []` or is added with a reason.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.PostureFixtures
  alias KilnCMS.SystemActorGrants

  # The two saves: a person's, and the editor's own draft autosave.
  @take_content_input [:autosave, :update]
  @takedown_fields [:expiry_action, :unpublish_at]

  @bookkeeping %{
    reindex_search_text: %{search_text: "nope"},
    set_embedding: %{embedding: nil},
    set_next_occurrence: %{next_occurrence_at: nil}
  }

  defp content_resources do
    :kiln_cms
    |> Application.fetch_env!(:ash_domains)
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
    |> Enum.filter(&SystemActorGrants.content_type?/1)
  end

  test "the walk finds the compiled types and the entries of dynamic ones" do
    for resource <- [CMS.Page, CMS.Post, CMS.Entry],
        do: assert(resource in content_resources())
  end

  test "only a save accepts a takedown field" do
    for resource <- content_resources() do
      taking =
        for %{type: :update} = action <- Ash.Resource.Info.actions(resource),
            Enum.any?(@takedown_fields, &(&1 in action.accept)),
            do: action.name

      assert Enum.sort(taking) == @take_content_input,
             "#{inspect(resource)}: only #{inspect(@take_content_input)} may accept " <>
               "#{inspect(@takedown_fields)}, but these do: #{inspect(taking)}. " <>
               "Give an internal action `accept []`."
    end
  end

  for {action, input} <- @bookkeeping do
    test "#{action} is refused to an editor and still open to its caller" do
      page =
        CMS.create_page!(
          %{title: "Internal", slug: "internal-#{System.unique_integer([:positive])}"},
          authorize?: false
        )

      changeset = fn opts ->
        Ash.Changeset.for_update(
          page,
          unquote(action),
          unquote(Macro.escape(input)),
          [tenant: page.org_id] ++ opts
        )
      end

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.update(changeset.(actor: PostureFixtures.user(:editor)))

      assert {:ok, _page} = Ash.update(changeset.(caller(unquote(action))))
    end
  end

  # As each action's one caller runs it.
  defp caller(:reindex_search_text), do: [actor: KilnCMS.SystemActor.new(:firing)]
  defp caller(:set_embedding), do: [actor: KilnCMS.SystemActor.new(:search)]
  defp caller(:set_next_occurrence), do: [authorize?: false]
end
