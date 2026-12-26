defmodule KilnCMS.Security.Posture.Checks.FormFileUploads do
  @moduledoc """
  Security posture check (#2263): whether the forms that have a file upload
  field are held to a human check.

  A file a visitor sends is read only after a **passed** human check
  (`KilnCMS.Forms.Uploads`). A form with a file field that is not held to one
  takes no file: its optional file fields are not shown, and a form with a
  required one is closed. That is safe, and it is almost never what the
  admin who added the field wants, so it is **Review**, never **Fix now**.

  **Not applicable** while no form on the deployment has a file field.

  What is counted is what the operator's configuration and each form's own
  setting say: a form that does not ask for a check, and that the check is
  off for forms or has no usable provider in the operator's settings. A
  site's own verification settings are not read: one with its own keys takes
  files where the operator set none up, and one whose own settings are off
  or broken takes none. The form builder says which, on the form itself.

  `assess/3` judges the counts, so a test needs no form.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Challenge
  alias KilnCMS.Repo
  alias KilnCMS.Security.Posture

  @impl Kiln.Security.Check
  def id, do: "core.form_file_uploads"

  @impl Kiln.Security.Check
  def title, do: gettext("File uploads on forms")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "A form takes a file only after a passed human check, so automated uploads never reach the scanner or storage."
      )

  @impl Kiln.Security.Check
  def scope, do: :deployment

  @impl Kiln.Security.Check
  def run(_context) do
    {with_files, unchecked} = counts()
    assess(with_files, unchecked, Challenge.forms_available?(Challenge.config()))
  end

  # How many forms, across sites, have a file upload field, and how many of
  # those do not ask for a human check. Two counts leave the query: no row,
  # name or site.
  defp counts do
    query =
      from(form in "forms",
        where:
          form.id in subquery(
            from(field in "form_fields",
              where: field.field_type == "file",
              select: field.form_id
            )
          ),
        select: {count(form.id), filter(count(form.id), form.challenge != "always")}
      )

    Repo.one(query)
  end

  @doc false
  # The judgement, apart from the forms and the configuration it is about.
  @spec assess(non_neg_integer(), non_neg_integer(), boolean()) ::
          Kiln.Security.Check.Result.t()
  def assess(0, _unchecked, _check_available?) do
    n_a(
      gettext("No form has a file upload field."),
      opts(%{forms_with_file_fields: 0})
    )
  end

  def assess(with_files, _unchecked, false) do
    warn(
      gettext(
        "Human verification is off or not set up for forms in this installation's settings. A form takes no files unless its site has its own verification set up, and a form with a required file upload is closed."
      ),
      opts(%{forms_with_file_fields: with_files, check_available: false})
    )
  end

  def assess(with_files, 0, true) do
    pass(
      gettext("Every form with a file upload field asks for a human check."),
      opts(%{forms_with_file_fields: with_files, check_available: true, unchecked: 0})
    )
  end

  def assess(with_files, unchecked, true) do
    warn(
      ngettext(
        "%{count} form has a file upload field and asks for no human check, so it takes no files. Turn on human verification for it.",
        "%{count} forms have a file upload field and ask for no human check, so they take no files. Turn on human verification for them.",
        unchecked
      ),
      opts(%{forms_with_file_fields: with_files, check_available: true, unchecked: unchecked})
    )
  end

  defp opts(facts), do: [docs_url: Posture.docs_url("file-uploads-on-forms"), facts: facts]
end
