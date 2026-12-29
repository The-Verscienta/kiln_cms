defmodule Rankscore.DropQuotedRequestsMigrationTest do
  @moduledoc """
  The data migration that cuts request text out of stored sync errors. Rows are
  written as an earlier release wrote them.
  """
  use KilnCMS.DataCase, async: false

  @version 20_261_227_160_100
  @migration KilnCMS.Repo.Migrations.DropQuotedRequestsFromRankscoreErrors
  @file_path Path.expand(
               "../priv/repo/migrations/20261227160100_drop_quoted_requests_from_rankscore_errors.exs",
               __DIR__
             )

  @sentinel "S3NTINEL"
  @refused ~s(request failed: %Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, "x-api-key", "#{@sentinel}\\n"}})
  @refused_cut "request failed: %Req.HTTPError{…"

  @cases [
    {"could not list articles: the request failed: " <> @refused,
     "could not list articles: the request failed: " <> @refused_cut},
    {"The hero image was not imported: " <>
       "blocked redirect from https://h.test/#{@sentinel}: must use HTTPS",
     "The hero image was not imported: blocked redirect from…"},
    {"the import crashed: host is required for url: https:///#{@sentinel}\nmore",
     "the import crashed…"},
    {~s(The hero image was not imported: {:fetch_crashed, "#{@sentinel}"}),
     "The hero image was not imported: {:fetch_crashed…"},
    # What the plugin wrote after the error stays, quoted or not.
    {"The hero image was not imported: #{@refused} " <>
       "Publishing was switched off before this was published.",
     "The hero image was not imported: #{@refused_cut} " <>
       "Publishing was switched off before this was published."},
    {~s(The hero image was not imported: #{@refused} Not published: title "Kiln" is taken),
     ~s(The hero image was not imported: #{@refused_cut} Not published: title "Kiln" is taken)},
    # Every error in a note, with the plugin's sentences kept.
    {"The hero image was not imported: #{@refused} " <>
       "Publishing was switched off before this was published. " <>
       "Not published: the request failed: #{@refused}",
     "The hero image was not imported: #{@refused_cut} " <>
       "Publishing was switched off before this was published. " <>
       "Not published: the request failed: #{@refused_cut}"},
    {"The hero image was not imported: blocked redirect from https://a: b#{@sentinel}@h.test/: " <>
       "must use HTTPS Not published: host is required for url: #{@sentinel} " <>
       "Someone moved the post on before it was published. #{@refused}",
     "The hero image was not imported: blocked redirect from… Not published: " <>
       "host is required for url… Someone moved the post on before it was published. " <>
       @refused_cut},
    # Nothing to cut.
    {~s(Not published: title "Kiln" is taken), ~s(Not published: title "Kiln" is taken)},
    {"The hero image was not imported: {:http_status, 404}",
     "The hero image was not imported: {:http_status, 404}"},
    {"the request failed: request failed: %Req.TransportError{reason: :timeout}",
     "the request failed: request failed: %Req.TransportError{reason: :timeout}"},
    {nil, nil}
  ]

  setup do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(@file_path)
    :ok
  end

  defp migrate!(direction \\ :up) do
    Ecto.Migration.Runner.run(
      Repo,
      Repo.config(),
      @version,
      @migration,
      :forward,
      direction,
      direction,
      log: false
    )
  end

  defp insert!(table, column, extra) do
    for {text, _expected} <- @cases do
      id = Ecto.UUID.bingenerate()
      row = Map.merge(%{id: id, org_id: Ecto.UUID.bingenerate()}, extra.())
      Repo.insert_all(table, [Map.put(row, column, text)])
      id
    end
  end

  defp stored(table, column, ids) do
    %{rows: rows} =
      Repo.query!("SELECT id, #{column}, ctid::text FROM #{table} WHERE id = ANY($1)", [ids])

    found = Map.new(rows, fn [id | rest] -> {id, rest} end)
    Enum.map(ids, &Map.fetch!(found, &1))
  end

  test "cuts feeds' errors and articles' notes, and a second run writes nothing" do
    feeds = insert!("rankscore_feeds", :last_error, fn -> %{} end)

    articles =
      insert!("rankscore_articles", :note, fn -> %{article_id: Ecto.UUID.bingenerate()} end)

    migrate!(:down)
    assert Enum.map(stored("rankscore_feeds", "last_error", feeds), &hd/1) == texts(0)
    migrate!()

    first = {
      stored("rankscore_feeds", "last_error", feeds),
      stored("rankscore_articles", "note", articles)
    }

    for rows <- Tuple.to_list(first), do: assert(Enum.map(rows, &hd/1) == texts(1))

    migrate!()

    assert first == {
             stored("rankscore_feeds", "last_error", feeds),
             stored("rankscore_articles", "note", articles)
           }
  end

  defp texts(position), do: Enum.map(@cases, &elem(&1, position))
end
