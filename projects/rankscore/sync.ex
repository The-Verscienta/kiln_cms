defmodule Rankscore.Sync do
  @moduledoc """
  One pass: find new articles, then import what is due.

  Every post and media write runs as the configured service account on the
  configured site, so Kiln's policies decide what it may do. The plugin's own
  records are written as `Rankscore.Imports.system/0`.
  """

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.ErrorSummary
  alias KilnCMS.FetchError
  alias KilnCMS.Media.Ingest
  alias Rankscore.Client
  alias Rankscore.Config
  alias Rankscore.Imports
  alias Rankscore.PostAttrs

  @retry_after_seconds 3600
  @hero_timeout :timer.seconds(30)
  @note_length 1000

  @doc "Runs one sync. An error is logged, and kept on the site's feed row once it has one."
  @spec run(Config.t()) :: :ok | {:error, String.t()}
  def run(%Config{} = config) do
    with {:ok, org} <- fetch_site(config),
         {:ok, author} <- fetch_author(config) do
      context = %{config: config, author: author, tenant: org.id}
      result = sync(context)
      record_result(context, result)
      result
    end
    |> log_error()
  end

  defp sync(context) do
    # Before any request: these need nothing from RankScore.
    context |> interrupted() |> Enum.each(&resume(&1, context))

    with {:ok, summaries} <- list(context),
         :ok <- track(summaries, context) do
      import_due(context)
    end
  end

  # The two lookups that can't run as the service account: they are what find
  # it and its site. Both come from operator settings, never from RankScore.
  defp fetch_site(config) do
    case Accounts.get_organization_by_slug(config.site, authorize?: false) do
      {:ok, %{id: _} = org} -> {:ok, org}
      _other -> {:error, "RANKSCORE_SITE: there is no site with the slug #{config.site}"}
    end
  end

  defp fetch_author(config) do
    case Accounts.get_user(config.actor_id, authorize?: false) do
      {:ok, %{id: _} = user} -> {:ok, user}
      _other -> {:error, "RANKSCORE_ACTOR_ID: there is no such user"}
    end
  end

  # ── Finding articles ──────────────────────────────────────────────────────

  defp list(%{config: config}) do
    case Client.list_articles(config) do
      {:ok, summaries} -> {:ok, summaries}
      {:error, reason} -> {:error, "could not list articles: #{describe(reason)}"}
    end
  end

  # On the first sync everything already there is `:skipped`. The feed row is
  # written last, so a first sync that stops halfway is still the first sync.
  defp track(summaries, context) do
    first_sync? = feed(context) == nil
    status = if first_sync?, do: :skipped, else: :pending

    known =
      [query: [select: [:article_id]]]
      |> Keyword.merge(read_opts(context))
      |> Imports.list_articles!()
      |> MapSet.new(& &1.article_id)

    # Oldest first, so posts are created in the order they were written.
    summaries
    |> Enum.reject(&MapSet.member?(known, &1.id))
    |> Enum.reverse()
    |> Enum.each(fn summary ->
      Imports.track_article!(
        %{article_id: summary.id, title: summary.title, status: status},
        system_opts(context)
      )
    end)

    if first_sync?, do: Imports.start_feed!(%{}, system_opts(context))
    :ok
  end

  # ── Importing ─────────────────────────────────────────────────────────────

  defp import_due(%{config: config} = context) do
    retry_before = DateTime.add(DateTime.utc_now(), -@retry_after_seconds, :second)

    retry_before
    |> Imports.due_articles!(config.import_existing?, read_opts(context))
    |> Enum.reduce_while(:ok, fn row, :ok ->
      case Client.get_article(config, row.article_id) do
        {:ok, article} ->
          import_article(row, article, context)
          {:cont, :ok}

        # Every other request would get the same answer, so the rest wait for
        # the next poll.
        {:error, reason} when reason in [:rate_limited, :unauthorized] ->
          {:halt, {:error, "stopped early: #{describe(reason)}"}}

        {:error, reason} ->
          fail(row, describe(reason), context)
          {:cont, :ok}
      end
    end)
  end

  # One article that breaks something must not stop every article after it.
  defp import_article(row, article, context) do
    with {:ok, attrs} <- PostAttrs.build(article),
         {row, attrs, note} = add_hero(row, attrs, article["hero_image_url"], context),
         {:ok, row} <- create_draft(row, attrs, note, context) do
      finish_publishing(row, context)
    else
      {:error, reason} -> fail(row, describe(reason), context)
    end
  rescue
    error ->
      Logger.error(
        "RankScore article #{row.article_id}: " <>
          describe(error) <> "\n" <> ErrorSummary.stacktrace(__STACKTRACE__)
      )

      fail(row, "the import crashed: #{describe(error)}", context)
  end

  defp create_draft(row, attrs, note, context) do
    opts = Keyword.put(system_opts(context), :context, %{rankscore_author: context.author})
    Imports.create_draft(row, attrs, context.config.publish?, %{note: note}, opts)
  end

  # Kept on the row as soon as it is stored, so a retry doesn't store it again.
  # A missing image is noted, and doesn't hold the article back.
  defp add_hero(%{hero_media_id: id} = row, attrs, _url, _context) when is_binary(id),
    do: {row, Map.put(attrs, :featured_image_id, id), nil}

  defp add_hero(row, attrs, url, context) when is_binary(url) and url != "" do
    opts = [
      actor: context.author,
      tenant: context.tenant,
      max_bytes: Ingest.max_image_size(),
      max_redirects: 3,
      fetch_timeout: @hero_timeout
    ]

    case Ingest.store_url(url, opts) do
      {:ok, item} ->
        row = Imports.record_hero!(row, %{hero_media_id: item.id}, system_opts(context))
        {row, Map.put(attrs, :featured_image_id, item.id), nil}

      {:error, reason} ->
        {row, attrs, clip("The hero image was not imported: #{describe(reason)}")}
    end
  end

  defp add_hero(row, attrs, _url, _context), do: {row, attrs, nil}

  # ── Publishing ────────────────────────────────────────────────────────────

  # Also finishes a row an earlier run was stopped on, so it looks at the post
  # as it is now, and at whether publishing is still switched on.
  defp finish_publishing(%{status: :publishing} = row, %{config: %{publish?: false}} = context),
    do: unpublished(row, "Publishing was switched off before this was published.", context)

  defp finish_publishing(%{status: :publishing} = row, context) do
    case fetch_post(row, context) do
      {:ok, %{state: :published}} ->
        published(row, context)

      {:ok, %{state: :draft} = post} ->
        publish(row, post, context)

      {:ok, _post} ->
        unpublished(row, "Someone moved the post on before it was published.", context)

      {:error, _} ->
        unpublished(row, "The post could not be read to publish it.", context)
    end
  end

  defp finish_publishing(row, _context), do: row

  # This runs before anything else, so a crash here must not stop the sync. The
  # row stays `:publishing`, and the next sync tries it again.
  defp resume(row, context) do
    finish_publishing(row, context)
  rescue
    error ->
      Logger.error(
        "RankScore article #{row.article_id}: " <>
          describe(error) <> "\n" <> ErrorSummary.stacktrace(__STACKTRACE__)
      )
  end

  defp publish(row, post, context) do
    case CMS.publish_post(post, author_opts(context)) do
      {:ok, _post} ->
        published(row, context)

      {:error, error} ->
        # An overlapping run may have published it first.
        case fetch_post(row, context) do
          {:ok, %{state: :published}} -> published(row, context)
          _other -> unpublished(row, "Not published: #{describe(error)}", context)
        end
    end
  end

  defp fetch_post(row, context), do: CMS.get_post(row.post_id, author_opts(context))

  defp published(row, context), do: Imports.record_published!(row, system_opts(context))

  defp unpublished(row, reason, context) do
    note = [row.note, reason] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
    Logger.warning("RankScore article #{row.article_id} is a draft. #{clip(reason)}")
    Imports.record_unpublished!(row, %{note: clip(note)}, system_opts(context))
  end

  # ── Records ───────────────────────────────────────────────────────────────

  # Not `!`: the row is refused when an overlapping run has since imported it.
  defp fail(row, reason, context) do
    Logger.warning("RankScore article #{row.article_id} was not imported: #{clip(reason)}")

    case Imports.record_failure(row, %{note: clip(reason)}, system_opts(context)) do
      {:ok, row} -> row
      {:error, _already_imported} -> row
    end
  end

  defp interrupted(context), do: Imports.interrupted_articles!(read_opts(context))

  defp feed(context), do: context |> read_opts() |> Imports.list_feeds!() |> List.first()

  defp record_result(context, result) do
    error =
      case result do
        :ok -> nil
        {:error, message} -> clip(message)
      end

    if feed = feed(context),
      do: Imports.record_sync!(feed, %{last_error: error}, system_opts(context))
  end

  # `authorize_with: :error`: a refused read must raise, not look like an
  # empty table, which here would mean "first sync" or "nothing imported yet".
  defp read_opts(context), do: Keyword.put(system_opts(context), :authorize_with, :error)

  defp system_opts(context), do: [actor: Imports.system(), tenant: context.tenant]

  defp author_opts(context), do: [actor: context.author, tenant: context.tenant]

  defp log_error({:error, message} = result) do
    Logger.error("RankScore sync: #{message}")
    result
  end

  defp log_error(:ok), do: :ok

  defp describe(:unauthorized), do: "RankScore refused the API key (401)"
  defp describe(:rate_limited), do: "RankScore's rate limit was reached (429)"
  defp describe(:not_found), do: "RankScore has no such article for this key (404)"
  defp describe(:bad_response), do: "RankScore's answer was not in the documented format"
  defp describe(:too_many_articles), do: "there are more articles than this plugin can list"
  defp describe({:http_status, status}), do: "the server answered #{status}"
  defp describe({:request_failed, reason}), do: "the request failed: #{reason}"
  defp describe(reason) when is_binary(reason), do: reason
  # `Ingest`'s own words: it takes the kind of error, not its message.
  defp describe({:unsafe_url, reason}) when is_binary(reason), do: "the URL #{reason}"
  defp describe({:fetch_crashed, kind}) when is_binary(kind), do: "the fetch crashed: #{kind}"

  # Ash's own message says what is wrong with the post. Any other exception's
  # may quote a request, whose headers hold the API key, or a row.
  defp describe(error) when is_exception(error) do
    case FetchError.strip_client(error) do
      ^error ->
        if ErrorSummary.foreign?(error),
          do: ErrorSummary.describe(error),
          else: Exception.message(error)

      stripped ->
        FetchError.message(stripped)
    end
  end

  defp describe(other), do: FetchError.describe(other)

  defp clip(text), do: String.slice(text, 0, @note_length)
end
