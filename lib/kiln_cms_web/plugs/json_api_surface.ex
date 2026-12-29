defmodule KilnCMSWeb.Plugs.JsonApiSurface do
  @moduledoc """
  Marks a JSON:API request in the Ash context (`kiln_api_surface: :json_api`),
  as the GraphQL schema marks a GraphQL document, so
  `KilnCMS.CMS.Changes.ReportWriteConflict` can answer a lost race for the two
  APIs and leave every other caller of the same actions alone.

  Also marks it as an API request
  (`KilnCMS.CMS.Preparations.CleanFormattedText.mark/1`).

  Merged into whatever context is already on the conn. Nothing in the request
  sets or changes it.
  """
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    context = Ash.PlugHelpers.get_context(conn) || %{}

    Ash.PlugHelpers.set_context(
      conn,
      context
      |> Map.put(:kiln_api_surface, :json_api)
      |> KilnCMS.CMS.Preparations.CleanFormattedText.mark()
    )
  end
end
