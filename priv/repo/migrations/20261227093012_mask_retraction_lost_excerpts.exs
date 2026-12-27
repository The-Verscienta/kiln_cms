defmodule KilnCMS.Repo.Migrations.MaskRetractionLostExcerpts do
  @moduledoc """
  Data migration (#2795): masks the webhook URL in the `retraction_lost`
  notices stored before #2793 (v1.10.0) masked it at write time.

  Such a notice's excerpt is `<endpoint URL> — <reason>`, cut at 500
  characters, and an incoming webhook's URL is its credential (ADR 0028).
  The URL becomes what `KilnCMS.Webhooks.display_url/1` shows for it, by a
  copy of that rule as it was when this was written: a migration must not
  change with the app. The reason stays, up to the first text it quotes:
  only wording that Kiln wrote itself is kept.

    * `a deleted endpoint — …` names no URL and is left alone, and so is an
      excerpt whose URL is already masked and whose reason quotes nothing, so
      a rerun changes nothing.
    * No ` — ` means the cut fell inside the URL: only its origin is kept. If
      the cut, or a ` — ` that belongs to the URL, fell before the path, what
      looks like the host may be a piece of the userinfo, so nothing of it is
      kept (`••••`).
    * The text after the first ` — ` is kept if it is a reason the delivery
      worker wrote (`@reason`). A URL may itself hold ` — `, so any other text
      may be more of the URL: the reason is looked for further on, and without
      one only the origin is kept.

  Hand-written *data* migration: Ash owns the schema, but a rewrite of stored
  text can't be generated. It runs in batches of 1,000 notices, each its own
  statement and commit (`@disable_ddl_transaction`), by keyset over `id`. An
  interrupted run starts over and rewrites only what is still unmasked. It
  matches the excerpt it read, so a notice changed or deleted meanwhile is
  left alone.

  It runs in the migration although `docs/releasing.md` puts backfills in a
  job or a release task (decided on #2795): it needs nobody to remember it,
  and a database restored from an older backup is masked by the same boot.

  It keeps Ecto's migration lock (no `@disable_migration_lock`), as
  `20261215011047_backfill_form_submission_limit_email` does and for its
  reason: of two nodes booting at once, the second must wait and then skip it.

  A node still on a release before v1.10.0 can store another full URL after
  this has run, so an upgrade from one of those stops the old nodes first.

  `down/0` does nothing: the URLs are gone, which is the point.
  """
  use Ecto.Migration

  @disable_ddl_transaction true

  @batch 1_000

  # `KilnCMS.Webhooks.RetractionLost` writes `<endpoint> — <reason>` and cuts
  # the whole at this many characters.
  @separator " — "
  @cut_at 500
  @no_endpoint "a deleted endpoint"

  # Every reason `KilnCMS.Webhooks.DeliveryWorker` gave a lost retraction
  # before v1.10.0. The first `.*` is greedy, so it is the last one in the
  # excerpt: a URL may hold text that looks like a reason.
  @reason ~r/\A.* — (endpoint (?:deleted|inactive|returned HTTP \d+)|(?:delivery failed: |blocked webhook URL: ).*)\z/su

  # Where a quoted string or an inspected binary starts.
  @quoted ~r/(?:"|<<).*\z/su

  @masked_url "••••"
  @elided_path "/…/"

  @next_notices """
  SELECT id, excerpt FROM notifications
  WHERE event = 'retraction_lost' AND excerpt IS NOT NULL AND id > $1
  ORDER BY id LIMIT $2
  """

  @mask """
  UPDATE notifications AS n
  SET excerpt = v.masked
  FROM unnest($1::uuid[], $2::text[], $3::text[]) AS v (id, excerpt, masked)
  WHERE n.id = v.id AND n.excerpt = v.excerpt
  """

  def up, do: mask_after(<<0::128>>)

  def down, do: :ok

  # Both statements carry unmasked URLs, so neither may reach the query log.
  # No timeout: `event` has no index, so finding a batch may read the table.
  @query_opts [timeout: :infinity, log: false]

  defp mask_after(after_id) do
    case repo().query!(@next_notices, [after_id, @batch], @query_opts).rows do
      [] ->
        :ok

      rows ->
        changed =
          for [id, excerpt] <- rows, masked = mask(excerpt), masked != excerpt do
            {id, excerpt, masked}
          end

        if changed != [] do
          {ids, excerpts, masked} = Enum.reduce(Enum.reverse(changed), {[], [], []}, &prepend/2)
          repo().query!(@mask, [ids, excerpts, masked], @query_opts)
        end

        rows |> List.last() |> hd() |> mask_after()
    end
  end

  defp prepend({id, excerpt, masked}, {ids, excerpts, all_masked}),
    do: {[id | ids], [excerpt | excerpts], [masked | all_masked]}

  defp mask(excerpt) do
    case String.split(excerpt, @separator, parts: 2) do
      [@no_endpoint, _reason] -> excerpt
      [url, rest] -> mask_url(url, rest, excerpt)
      [@no_endpoint] -> excerpt
      [cut_url] -> mask_cut(cut_url)
    end
  end

  defp mask_url(url, rest, excerpt) do
    case Regex.run(@reason, excerpt, capture: :all_but_first) do
      # The whole of `rest` is the reason, so `url` is the whole URL.
      [^rest] -> display_url(url) <> @separator <> unquoted(rest)
      [reason] -> mask_piece(url) <> @separator <> unquoted(reason)
      nil -> mask_piece(url)
    end
  end

  defp unquoted(reason), do: Regex.replace(@quoted, reason, "…")

  # One character less than the cut: a space it left at the end was trimmed.
  defp mask_cut(url) do
    if String.length(url) >= @cut_at - 1, do: mask_piece(url), else: origin_or_masked(url)
  end

  # The start of a URL that goes on: its host is known only once a path, a
  # query or a fragment has begun.
  defp mask_piece(url) do
    if Regex.match?(~r{\A[^/?#]*//[^/?#]*[/?#]}, url),
      do: origin_or_masked(url),
      else: @masked_url
  end

  defp origin_or_masked(url) do
    case parse(url) do
      {:ok, uri} -> origin(uri)
      :error -> @masked_url
    end
  end

  # From here on, `KilnCMS.Webhooks.display_url/1` as of this migration.

  defp display_url(url) do
    case parse(url) do
      {:ok, uri} -> origin(uri) <> elided_tail(uri)
      :error -> @masked_url
    end
  end

  defp parse(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri
      when is_binary(scheme) and scheme != "" and is_binary(host) and host != "" ->
        {:ok, uri}

      _unparseable ->
        :error
    end
  end

  defp origin(%URI{scheme: scheme, host: host, port: port}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    port = if port && port != URI.default_port(scheme), do: ":#{port}", else: ""
    "#{scheme}://#{host}#{port}"
  end

  defp elided_tail(%URI{path: path, query: query}) do
    tail = (path || "") <> if(query, do: "?" <> query, else: "")

    cond do
      String.starts_with?(tail, @elided_path) and String.length(tail) == 7 -> tail
      String.length(tail) >= 16 -> @elided_path <> String.slice(tail, -4, 4)
      true -> ""
    end
  end
end
