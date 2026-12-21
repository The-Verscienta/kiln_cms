defmodule KilnCMSWeb.FieldSelectionAdminTest do
  @moduledoc """
  The fields admin's "Which records can be picked" step (#2285, part 3): the
  inputs build the field's `selection`, the resource's own refusals show under
  the step, a stored selection round-trips untouched, and a sentence reads the
  setting back.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMSWeb.FieldSelection

  @password "password123456"

  defp authed_user(role) do
    email = "sel-admin-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp uniq, do: System.unique_integer([:positive])

  defp reference!(admin, attrs \\ %{}) do
    CMS.create_field_definition!(
      Map.merge(
        %{
          content_type: :post,
          name: "rel_#{uniq()}",
          label: "Related",
          field_type: :reference,
          target_type: "page"
        },
        attrs
      ),
      actor: admin
    )
  end

  defp open_edit(conn, admin, field) do
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/fields")
    lv |> element("#field-#{field.id} button[phx-click=edit]") |> render_click()
    lv
  end

  defp stored(field), do: CMS.get_field_definition!(field.id, authorize?: false).selection

  setup do
    admin = authed_user(:admin)

    CMS.create_field_definition!(
      %{content_type: :page, name: "fsa2_level", label: "Level", field_type: :integer},
      actor: admin
    )

    CMS.create_field_definition!(
      %{content_type: :page, name: "fsa2_featured", label: "Featured", field_type: :boolean},
      actor: admin
    )

    CMS.create_field_definition!(
      %{
        content_type: :page,
        name: "fsa2_secret",
        label: "Secret",
        field_type: :string,
        private: true
      },
      actor: admin
    )

    %{admin: admin, tag: CMS.create_tag!(%{name: "vegan", slug: "vegan-#{uniq()}"}, actor: admin)}
  end

  describe "editing a field" do
    test "builds the selection from the inputs and reads it back as a sentence", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)
      id = field.id

      html =
        lv
        |> form("#edit-field-#{id}",
          field_definition: %{
            sel: %{
              states: ["published"],
              owner: "self",
              sort: "title",
              by_type: %{"page" => %{tags_any: [ctx.tag.id]}}
            }
          }
        )
        |> render_change()

      assert html =~ "Published Page records, tagged vegan, created by the editor, by title."

      lv |> form("#edit-field-#{id}") |> render_submit()

      assert stored(field) == %{
               "states" => ["published"],
               "owner" => "self",
               "sort" => "title",
               "by_type" => %{"page" => %{"tags_any" => [ctx.tag.id]}}
             }
    end

    test "a field condition is cast to the field's type and offered only for plain fields", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)
      id = field.id
      step = "#edit-field-rules-#{id}-selection"

      assert has_element?(lv, "#{step}-type-page label", "Level")
      assert has_element?(lv, "#{step}-type-page label", "Featured")
      refute has_element?(lv, "#{step}-type-page label", "Secret")

      lv
      |> form("#edit-field-#{id}",
        field_definition: %{
          sel: %{
            by_type: %{
              "page" => %{
                fields: %{
                  "fsa2_level" => %{op: "in", value: "1, 2"},
                  "fsa2_featured" => %{op: "eq", value: "true"}
                }
              }
            }
          }
        }
      )
      |> render_submit()

      assert stored(field) == %{
               "by_type" => %{
                 "page" => %{
                   "fields" => %{"fsa2_level" => %{"in" => [1, 2]}, "fsa2_featured" => true}
                 }
               }
             }
    end

    test "a stored selection the inputs can express saves back unchanged", ctx do
      selection = %{
        "states" => ["draft", "published"],
        "by_type" => %{
          "page" => %{
            "tags_any" => [ctx.tag.id],
            "fields" => %{"fsa2_level" => %{"not_eq" => 3}, "fsa2_featured" => false}
          }
        }
      }

      field = reference!(ctx.admin, %{selection: selection})
      lv = open_edit(build_conn(), ctx.admin, field)
      lv |> form("#edit-field-#{field.id}") |> render_submit()

      assert stored(field) == selection
    end

    test "clearing every input clears the selection", ctx do
      field = reference!(ctx.admin, %{selection: %{"states" => ["published"]}})
      lv = open_edit(build_conn(), ctx.admin, field)

      lv
      |> form("#edit-field-#{field.id}", field_definition: %{sel: %{states: []}})
      |> render_submit()

      assert stored(field) == nil
    end

    test "turning the relationship into a plain value clears its selection", ctx do
      field = reference!(ctx.admin, %{selection: %{"states" => ["published"]}})
      lv = open_edit(build_conn(), ctx.admin, field)

      lv
      |> form("#edit-field-#{field.id}", field_definition: %{kind: "value"})
      |> render_change()

      lv |> form("#edit-field-#{field.id}") |> render_submit()
      render_async(lv, 2_000)

      saved = CMS.get_field_definition!(field.id, authorize?: false)
      assert {saved.field_type, saved.selection} == {:string, nil}
    end

    test "the resource's refusal shows under the step and saves nothing", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)
      id = field.id

      html =
        lv
        |> form("#edit-field-#{id}",
          field_definition: %{
            sel: %{by_type: %{"page" => %{fields: %{"fsa2_level" => %{op: "eq", value: "high"}}}}}
          }
        )
        |> render_submit()

      assert html =~ "must be a whole number"
      assert has_element?(lv, "#edit-field-rules-#{id}-selection p.text-error", "fsa2_level")
      assert stored(field) == nil
    end

    test "a condition on a tag that is gone is kept and flagged, not dropped", ctx do
      gone = CMS.create_tag!(%{name: "gone", slug: "gone-#{uniq()}"}, actor: ctx.admin)

      field =
        reference!(ctx.admin, %{
          selection: %{"by_type" => %{"page" => %{"tags_any" => [gone.id]}}}
        })

      CMS.destroy_tag!(gone, actor: ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)

      assert render(lv) =~ "(not found)"
    end

    test "ticking a second target type adds its block; unticking drops its conditions", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)
      id = field.id
      block = "#edit-field-rules-#{id}-selection-type-post"

      refute has_element?(lv, block)

      lv
      |> form("#edit-field-#{id}",
        field_definition: %{target_types: ["page", "post"]}
      )
      |> render_change()

      assert has_element?(lv, block)

      lv
      |> form("#edit-field-#{id}",
        field_definition: %{
          target_types: ["page", "post"],
          sel: %{by_type: %{"post" => %{tags_any: [ctx.tag.id]}}}
        }
      )
      |> render_change()

      lv
      |> form("#edit-field-#{id}", field_definition: %{target_types: ["page"]})
      |> render_submit()

      assert stored(field) == nil
    end
  end

  describe "create-on-type step" do
    test "saves the chosen type and reads it back", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)

      html =
        lv
        |> form("#edit-field-#{field.id}", field_definition: %{sel: %{create: "page"}})
        |> render_change()

      assert html =~ "Typing a new name offers to create a draft Page."
      lv |> form("#edit-field-#{field.id}") |> render_submit()

      assert stored(field) == %{"create" => %{"type" => "page"}}
    end

    test "is disabled, with the reason, while the filter excludes drafts", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)
      step = "#edit-field-rules-#{field.id}-selection"

      lv
      |> form("#edit-field-#{field.id}", field_definition: %{sel: %{states: ["published"]}})
      |> render_change()

      assert has_element?(lv, "#{step}-create-page[disabled]")
      assert has_element?(lv, "#{step}-create-page-why", "does not accept drafts")
    end
  end

  describe "Add new" do
    test "is on by default, and saving leaves the selection alone", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)
      step = "#edit-field-rules-#{field.id}-selection"

      assert has_element?(lv, "#{step}-add-new-on[checked]")
      lv |> form("#edit-field-#{field.id}") |> render_submit()

      assert stored(field) == nil
    end

    test "turning it off saves add_new: false, hides create-on-type and says so", ctx do
      field = reference!(ctx.admin, %{selection: %{"create" => %{"type" => "page"}}})
      lv = open_edit(build_conn(), ctx.admin, field)
      step = "#edit-field-rules-#{field.id}-selection"

      html =
        lv
        |> form("#edit-field-#{field.id}", field_definition: %{sel: %{add_new: "false"}})
        |> render_change()

      assert html =~ "Editors can&#39;t add new records from here."
      refute has_element?(lv, "#{step}-create")

      lv |> form("#edit-field-#{field.id}") |> render_submit()
      assert stored(field) == %{"add_new" => false}
    end

    test "turning it back on clears the setting", ctx do
      field = reference!(ctx.admin, %{selection: %{"add_new" => false}})
      lv = open_edit(build_conn(), ctx.admin, field)
      step = "#edit-field-rules-#{field.id}-selection"

      refute has_element?(lv, "#{step}-add-new-on[checked]")

      lv
      |> form("#edit-field-#{field.id}", field_definition: %{sel: %{add_new: "true"}})
      |> render_submit()

      assert stored(field) == nil
    end
  end

  describe "adding a field" do
    test "a new relationship can carry a selection", ctx do
      {:ok, lv, _html} = build_conn() |> log_in(ctx.admin) |> live(~p"/editor/fields")
      name = "new_rel_#{uniq()}"

      lv
      |> form("#new-field-form", field_definition: %{kind: "relationship"})
      |> render_change()

      lv
      |> form("#new-field-form",
        field_definition: %{
          label: "New rel",
          name: name,
          scopes: ["post"],
          target_types: ["page"],
          sel: %{states: ["published"]}
        }
      )
      |> render_submit()

      field =
        CMS.list_field_definitions!(actor: ctx.admin)
        |> Enum.find(&(&1.name == name))

      assert field.selection == %{"states" => ["published"]}
    end
  end

  describe "editor filters (#3224)" do
    test "ticking them saves selection.filters in a fixed order and reads it back", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)
      step = "#edit-field-rules-#{field.id}-selection"

      assert has_element?(lv, "#{step}-filters legend", "Let editors narrow the search by")
      refute has_element?(lv, "#{step}-filter-tag[checked]")

      html =
        lv
        |> form("#edit-field-#{field.id}",
          field_definition: %{sel: %{filters: ["tag", "category"]}}
        )
        |> render_change()

      assert html =~ "Editors can narrow the search by category and tag."

      lv |> form("#edit-field-#{field.id}") |> render_submit()

      assert stored(field) == %{"filters" => ["category", "tag"]}

      lv = open_edit(build_conn(), ctx.admin, field)
      assert has_element?(lv, "#{step}-filter-category[checked]")
      assert has_element?(lv, "#{step}-filter-tag[checked]")
    end

    test "one filter reads as its own sentence and keeps the other conditions", ctx do
      field = reference!(ctx.admin, %{selection: %{"states" => ["published"]}})
      lv = open_edit(build_conn(), ctx.admin, field)

      html =
        lv
        |> form("#edit-field-#{field.id}",
          field_definition: %{sel: %{states: ["published"], filters: ["tag"]}}
        )
        |> render_change()

      assert html =~ "Published Page records, newest first. Editors can narrow the search by tag."

      lv |> form("#edit-field-#{field.id}") |> render_submit()
      assert stored(field) == %{"states" => ["published"], "filters" => ["tag"]}
    end

    test "unticking removes the key, and a selection left empty is cleared", ctx do
      field =
        reference!(ctx.admin, %{selection: %{"sort" => "title", "filters" => ["category"]}})

      lv = open_edit(build_conn(), ctx.admin, field)

      lv
      |> form("#edit-field-#{field.id}", field_definition: %{sel: %{filters: []}})
      |> render_submit()

      assert stored(field) == %{"sort" => "title"}

      field = reference!(ctx.admin, %{selection: %{"filters" => ["category", "tag"]}})
      lv = open_edit(build_conn(), ctx.admin, field)

      lv
      |> form("#edit-field-#{field.id}", field_definition: %{sel: %{filters: []}})
      |> render_submit()

      assert stored(field) == nil
    end

    test "a forged filter value is refused by the resource and saves nothing", ctx do
      field = reference!(ctx.admin)
      lv = open_edit(build_conn(), ctx.admin, field)
      id = field.id

      # Not a box the form shows: the hand-sent value reaches the resource.
      html =
        lv
        |> element("#edit-field-#{id}")
        |> render_submit(%{field_definition: %{sel: %{filters: ["category", "author"]}}})

      assert html =~ "filters must be a list among category, tag"
      assert has_element?(lv, "#edit-field-rules-#{id}-selection p.text-error")
      assert stored(field) == nil
    end

    test "warns when the site has more tags than the picker's select lists", ctx do
      cap = KilnCMS.CMS.ReferenceSelection.filter_option_cap()

      for n <- 1..cap do
        CMS.create_tag!(%{name: "Many #{n}", slug: "many-#{n}-#{uniq()}"}, actor: ctx.admin)
      end

      field = reference!(ctx.admin, %{selection: %{"filters" => ["category", "tag"]}})
      lv = open_edit(build_conn(), ctx.admin, field)
      step = "#edit-field-rules-#{field.id}-selection"

      assert has_element?(
               lv,
               "#{step}-filter-tag-too-many",
               "more than #{cap} tags, so the picker will not show the tag select"
             )

      refute has_element?(lv, "#{step}-filter-category-too-many")

      lv
      |> form("#edit-field-#{field.id}", field_definition: %{sel: %{filters: ["category"]}})
      |> render_change()

      refute has_element?(lv, "#{step}-filter-tag-too-many")
    end

    test "the tag warning follows the picker: no warning once every target names its tags",
         ctx do
      cap = KilnCMS.CMS.ReferenceSelection.filter_option_cap()

      [first | _] =
        for n <- 1..cap do
          CMS.create_tag!(%{name: "Many #{n}", slug: "many-#{n}-#{uniq()}"}, actor: ctx.admin)
        end

      # Only one of the two targets names its tags: the picker lists every
      # tag of the site, so the warning stays.
      field =
        reference!(ctx.admin, %{
          target_type: nil,
          target_types: ["page", "post"],
          selection: %{
            "filters" => ["tag"],
            "by_type" => %{"page" => %{"tags_any" => [first.id]}}
          }
        })

      lv = open_edit(build_conn(), ctx.admin, field)
      step = "#edit-field-rules-#{field.id}-selection"

      assert has_element?(lv, "#{step}-filter-tag-too-many")

      # Both name their tags: the picker offers just those, well under the cap.
      lv
      |> form("#edit-field-#{field.id}",
        field_definition: %{sel: %{by_type: %{"post" => %{tags_any: [first.id]}}}}
      )
      |> render_change()

      refute has_element?(lv, "#{step}-filter-tag-too-many")
    end

    test "says a ticked category filter has nothing to narrow when every target pins one",
         ctx do
      category = CMS.create_category!(%{name: "Mains", slug: "mains-#{uniq()}"}, actor: ctx.admin)

      field =
        reference!(ctx.admin, %{
          target_type: nil,
          target_types: ["page", "post"],
          selection: %{
            "filters" => ["category"],
            "by_type" => %{"page" => %{"category" => category.id}}
          }
        })

      lv = open_edit(build_conn(), ctx.admin, field)
      step = "#edit-field-rules-#{field.id}-selection"
      note = "#{step}-filter-category-pinned"

      refute has_element?(lv, note)

      lv
      |> form("#edit-field-#{field.id}",
        field_definition: %{sel: %{by_type: %{"post" => %{category: category.id}}}}
      )
      |> render_change()

      assert has_element?(
               lv,
               note,
               "Every target type already pins a category, so this filter has nothing to narrow."
             )

      refute has_element?(lv, "#{step}-filter-category-too-many")

      # Not ticked: nothing to say.
      lv
      |> form("#edit-field-#{field.id}", field_definition: %{sel: %{filters: []}})
      |> render_change()

      refute has_element?(lv, note)
    end
  end

  describe "FieldSelection.unpack/3" do
    @catalog %{"page" => [%{name: "fsa2_level", field_type: :integer}]}

    test "leaves params without the step alone" do
      assert FieldSelection.unpack(%{"label" => "x"}, ["page"], @catalog) == %{"label" => "x"}
    end

    test "drops the rows of a non-relationship and clears the selection" do
      params = %{"field_type" => "string", "sel" => %{"states" => ["draft"]}}

      assert FieldSelection.unpack(params, [], @catalog) == %{
               "field_type" => "string",
               "selection" => nil
             }
    end

    test "drops types that are not targets and blank rows" do
      params = %{
        "field_type" => "reference",
        "sel" => %{
          "_" => "1",
          "by_type" => %{
            "post" => %{"tags_any" => ["x"]},
            "page" => %{"fields" => %{"fsa2_level" => %{"op" => "eq", "value" => " "}}}
          }
        }
      }

      assert %{"selection" => nil} = FieldSelection.unpack(params, ["page"], @catalog)
    end

    test "stores filters in a fixed order and passes an unknown one on" do
      unpack = fn filters ->
        %{"field_type" => "reference", "sel" => %{"filters" => filters}}
        |> FieldSelection.unpack(["page"], @catalog)
        |> Map.get("selection")
      end

      assert unpack.(["tag", "", "category", "tag"]) == %{"filters" => ["category", "tag"]}
      assert unpack.(["author", "tag"]) == %{"filters" => ["tag", "author"]}
      assert unpack.([""]) == nil
    end
  end
end
