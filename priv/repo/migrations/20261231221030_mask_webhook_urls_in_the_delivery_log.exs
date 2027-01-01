defmodule KilnCMS.Repo.Migrations.MaskWebhookUrlsInTheDeliveryLog do
  @moduledoc """
  Data migration (#2794): masks the endpoint URLs in the webhook delivery log,
  `webhook_deliveries.endpoint_url` and the `endpoint_url` a test ping's payload
  carries. An incoming webhook's URL is its credential (ADR 0028), and nothing
  delivers to these copies: the worker posts to the endpoint's own URL.

  A URL becomes what `KilnCMS.Webhooks.display_url/1` shows for it, by a copy of
  that rule as it was when this was written: a migration must not change with
  the app. The rule leaves a masked URL as it is, so a rerun changes nothing.

  Built like `20261227093012_mask_retraction_lost_excerpts`: batches of 1,000
  rows by keyset over `id`, each its own statement and commit
  (`@disable_ddl_transaction`), under Ecto's migration lock, matching the values
  it read. An interrupted run starts over.

  A node of the previous release writes full URLs until the deploy is over.
  `KilnCMS.Webhooks.UrlBackfill` masks those later.

  `down/0` does nothing: the URLs are gone, which is the point.
  """
  use Ecto.Migration

  @disable_ddl_transaction true

  @batch 1_000

  @masked_url "••••"
  @elided_path "/…/"

  @next_deliveries """
  SELECT id, endpoint_url,
         CASE WHEN event = 'ping' AND jsonb_typeof(payload) = 'object'
                   AND jsonb_typeof(payload->'endpoint_url') = 'string'
              THEN payload->>'endpoint_url' END
  FROM webhook_deliveries
  WHERE id > $1
  ORDER BY id LIMIT $2
  """

  @mask """
  UPDATE webhook_deliveries AS d
  SET endpoint_url = v.new_url,
      payload = CASE WHEN v.new_ping IS NULL THEN d.payload
                     ELSE jsonb_set(d.payload, '{endpoint_url}', to_jsonb(v.new_ping)) END
  FROM unnest($1::uuid[], $2::text[], $3::text[], $4::text[], $5::text[])
       AS v (id, old_url, new_url, old_ping, new_ping)
  WHERE d.id = v.id
    AND d.endpoint_url IS NOT DISTINCT FROM v.old_url
    AND (v.new_ping IS NULL OR d.payload->>'endpoint_url' = v.old_ping)
  """

  # Both statements carry full URLs, so neither may reach the query log. No
  # timeout: the last batch may read what is left of the table.
  @query_opts [timeout: :infinity, log: false]

  def up, do: mask_after(<<0::128>>)

  def down, do: :ok

  defp mask_after(after_id) do
    case repo().query!(@next_deliveries, [after_id, @batch], @query_opts).rows do
      [] ->
        :ok

      rows ->
        changed =
          for [id, url, ping] <- rows,
              {masked_url, masked_ping} = {mask(url), mask(ping)},
              masked_url != url or masked_ping != ping,
              do: [id, url, masked_url, ping, masked_ping]

        if changed != [], do: repo().query!(@mask, Enum.zip_with(changed, & &1), @query_opts)

        rows |> List.last() |> hd() |> mask_after()
    end
  end

  defp mask(nil), do: nil
  defp mask(url), do: display_url(url)

  # From here on, `KilnCMS.Webhooks.display_url/1` as of this migration.

  defp display_url(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri
      when is_binary(scheme) and scheme != "" and is_binary(host) and host != "" ->
        origin(uri) <> elided_tail(uri)

      _unparseable ->
        @masked_url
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
