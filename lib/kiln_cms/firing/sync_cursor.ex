defmodule KilnCMS.Firing.SyncCursor do
  @moduledoc """
  The signed cursor of the sync API (`GET /api/sync`, `KilnCMS.Firing.Sync`),
  and the event id of the change feed's SSE transport (`GET /api/feed`,
  `KilnCMSWeb.FeedStream`), which is the same token: an id the stream hands out
  is a cursor `/api/sync` accepts, and the other way round.

  Signed, not encrypted: nothing in it is secret (instants, a type name and
  the last id already sent), but every part of it steers a query, so the
  client must not be able to edit it. Bound to the org it was issued for.

  A token carries `%{"o" => org id, "t" => type name or nil, "s" => surface,
  "p" => position}`, the position encoded as `["i", started_at, after]` or
  `["d", since, until, after]` (microseconds since the epoch), and — only when
  a page left documents pending — `"q" => [[storage resource name, id], …]`,
  the documents still owed to the client (`KilnCMS.Firing.Sync`, "A document
  whose artifact is not ready"). A token without `"q"` owes nothing, so every
  cursor signed before `"q"` existed still verifies. Signed with the
  endpoint's secret, so rotating `SECRET_KEY_BASE` invalidates every cursor.
  """

  @salt "kiln sync cursor"
  @endpoint KilnCMSWeb.Endpoint

  @surfaces KilnCMS.Firing.Surfaces.name_map()

  @typedoc "What a cursor scopes a sync to, and where it stands."
  @type t :: %{
          type: String.t() | nil,
          surface: atom(),
          position: KilnCMS.Firing.Sync.position(),
          pending: [{String.t(), Ash.UUID.t()}]
        }

  @doc """
  Sign `position` for `org_id`, scoped to `type` (or every type) and
  `surface`, carrying the `pending` documents (`{storage resource name, id}`)
  the next page must serve first.
  """
  @spec sign(
          Ash.UUID.t(),
          String.t() | nil,
          atom() | String.t(),
          KilnCMS.Firing.Sync.position(),
          [{String.t(), Ash.UUID.t()}]
        ) :: String.t()
  def sign(org_id, type, surface, position, pending \\ []) do
    token = %{
      "o" => org_id,
      "t" => type,
      "s" => to_string(surface),
      "p" => encode_position(position)
    }

    token =
      if pending == [],
        do: token,
        else: Map.put(token, "q", Enum.map(pending, fn {name, id} -> [name, id] end))

    Phoenix.Token.sign(@endpoint, @salt, token)
  end

  @doc """
  Verify `token` as a cursor of `org_id`. `:error` for anything else: tampered
  with, issued for another site, signed under a rotated secret, or naming a
  surface or position this build does not know.
  """
  @spec verify(String.t(), Ash.UUID.t()) :: {:ok, t()} | :error
  def verify(token, org_id) when is_binary(token) do
    with {:ok, %{"o" => ^org_id, "t" => type, "s" => surface, "p" => position} = claims} <-
           Phoenix.Token.verify(@endpoint, @salt, token, max_age: :infinity),
         {:ok, surface} <- Map.fetch(@surfaces, surface),
         {:ok, position} <- decode_position(position),
         {:ok, pending} <- decode_pending(Map.get(claims, "q", [])) do
      {:ok, %{type: type, surface: surface, position: position, pending: pending}}
    else
      _invalid -> :error
    end
  end

  def verify(_token, _org_id), do: :error

  defp encode_position({:initial, started_at, after_key}),
    do: ["i", usec(started_at), encode_after(after_key)]

  defp encode_position({:delta, since, until, after_key}),
    do: ["d", usec(since), usec(until), encode_after(after_key)]

  defp encode_after(nil), do: nil
  defp encode_after({name, id}), do: [name, id]

  defp decode_position(["i", started_at, after_key]) when is_integer(started_at) do
    with {:ok, after_key} <- decode_after(after_key),
         do: {:ok, {:initial, from_usec(started_at), after_key}}
  end

  defp decode_position(["d", since, until, after_key]) when is_integer(since) do
    with {:ok, after_key} <- decode_after(after_key),
         do: {:ok, {:delta, from_usec(since), until && from_usec(until), after_key}}
  end

  defp decode_position(_other), do: :error

  defp decode_pending(keys) when is_list(keys) do
    Enum.reduce_while(keys, {:ok, []}, fn
      [name, id], {:ok, acc} when is_binary(name) and is_binary(id) ->
        {:cont, {:ok, [{name, id} | acc]}}

      _other, _acc ->
        {:halt, :error}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      :error -> :error
    end
  end

  defp decode_pending(_other), do: :error

  defp decode_after(nil), do: {:ok, nil}
  defp decode_after([name, id]) when is_binary(name) and is_binary(id), do: {:ok, {name, id}}
  defp decode_after(_other), do: :error

  defp usec(nil), do: nil
  defp usec(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  defp from_usec(usec), do: DateTime.from_unix!(usec, :microsecond)
end
