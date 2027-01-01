defmodule KilnCMS.Security.Posture.Checks.FormFileUploadsTest do
  @moduledoc """
  `core.form_file_uploads` (#2263): silent while no form has a file field,
  Review while a form with one is not held to a human check, since it then
  takes no file.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Security.Posture.Checks.FormFileUploads

  test "no file field anywhere is not applicable" do
    assert %{status: :n_a, facts: %{forms_with_file_fields: 0}} =
             FormFileUploads.assess(0, 0, true)

    assert %{status: :n_a} = FormFileUploads.assess(0, 0, false)
  end

  test "a check that is off or not set up for forms is a warning, whatever the forms ask" do
    for unchecked <- [0, 2] do
      assert %{status: :warn, summary: summary, facts: %{check_available: false}} =
               FormFileUploads.assess(2, unchecked, false)

      assert summary =~ "A form takes no files unless its site has its own verification set up"
    end
  end

  test "forms that ask for no check are counted; none passes" do
    assert %{status: :pass, facts: %{unchecked: 0}} = FormFileUploads.assess(3, 0, true)

    assert %{status: :warn, summary: one, facts: %{unchecked: 1}} =
             FormFileUploads.assess(3, 1, true)

    assert one =~ "1 form has a file upload field and asks for no human check"

    assert %{status: :warn, summary: two} = FormFileUploads.assess(3, 2, true)
    assert two =~ "2 forms have a file upload field"
  end
end

defmodule KilnCMS.Security.Posture.Checks.FormFileUploadsRunTest do
  # Changes the human-verification application environment.
  use KilnCMS.DataCase, async: false

  import KilnCMS.PostureFixtures, only: [context: 2]

  alias KilnCMS.CMS
  alias KilnCMS.Security.Posture.Checks.FormFileUploads

  describe "run/1" do
    defp form!(org, attrs, fields) do
      form =
        CMS.create_form!(
          Map.merge(%{name: "Jobs", slug: "ffu-#{System.unique_integer([:positive])}"}, attrs),
          authorize?: false,
          tenant: org.id
        )

      for {name, type} <- fields do
        CMS.create_form_field!(
          %{form_id: form.id, name: name, label: name, field_type: type},
          authorize?: false,
          tenant: org.id
        )
      end

      form
    end

    test "counts the forms with a file field across sites, and those that ask for no check" do
      KilnCMS.ChallengeFixtures.enable!()
      run = fn -> FormFileUploads.run(context(nil, build_env: :prod)) end

      assert %{status: :n_a} = run.()

      org = KilnCMS.OrgFixtures.org("ffu-check")
      form!(org, %{}, [{"letter", :string}])
      assert %{status: :n_a} = run.()

      form!(org, %{challenge: :always}, [{"cv", :file}, {"photo", :file}])
      assert %{status: :pass, facts: %{forms_with_file_fields: 1, unchecked: 0}} = run.()

      form!(org, %{}, [{"cv", :file}])
      assert %{status: :warn, facts: %{forms_with_file_fields: 2, unchecked: 1}} = run.()

      # The operator's switch for forms: no form takes a file.
      KilnCMS.ChallengeFixtures.enable!(forms: false)
      assert %{status: :warn, facts: %{check_available: false}} = run.()
    end
  end
end
