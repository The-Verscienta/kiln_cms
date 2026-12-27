defmodule KilnCMS.CMS.Validations.ReadbackUrlTemplate do
  @moduledoc """
  A read-back target's `url_template` is an address Kiln may fetch (#3951):
  `KilnCMS.Readback.Template`'s rules on its shape, then the outbound rules
  every webhook address passes (`KilnCMS.Webhooks.SafeUrl`). Both run again on
  the filled-in address before each request; here they give the admin an answer
  while the form is open.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Readback.Template
  alias KilnCMS.Webhooks.SafeUrl

  @impl true
  def validate(changeset, _opts, _context) do
    with true <- Ash.Changeset.changing_attribute?(changeset, :url_template),
         template when is_binary(template) <-
           Ash.Changeset.get_attribute(changeset, :url_template),
         {:error, message} <- check(template) do
      {:error, InvalidAttribute.exception(field: :url_template, message: message)}
    else
      _unchanged_or_valid -> :ok
    end
  end

  defp check(template) do
    with :ok <- Template.validate(template) do
      # The host is literal, so any filling-in has the address's own host.
      {:ok, sample} = Template.expand(template, %{slug: "x", locale: "x", id: "x"})
      SafeUrl.validate(sample)
    end
  end
end
