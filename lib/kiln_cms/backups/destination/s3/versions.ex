defmodule KilnCMS.Backups.Destination.S3.Versions do
  @moduledoc """
  Deleting one backup file from an S3 destination for retention, versions
  and all (#3918, ADR 0064).

  In a bucket with versioning on, `DeleteObject` deletes nothing: it adds a
  delete marker, the object leaves the listing, and every version stays and
  is billed. `prune/3` removes the versions and delete markers of the one
  key it is given, which retention chose. It never lists and deletes by a
  prefix, and never touches a key retention didn't choose: the backlog of
  versions older than this code, and the Test button's probes, are a
  lifecycle rule's to remove.

  ## The order

    1. `ListObjectVersions` for the key, every page, keeping only entries
       whose key is exactly this one (`prefix=` also answers `name.age`).
    2. Every entry that is not the current version (older versions and
       delete markers) is deleted by its version id.
    3. Only when all of those went, the current version is deleted, by its
       version id. No delete without a version id is sent, so no delete
       marker is added.
    4. The key's versions are listed once more. Anything still there (a
       version written meanwhile, a store that named the wrong one current)
       is said: `{:ok, :versions_remain}`, never `:ok`.

  ## What the store keeps

  A version the store won't delete, because it is under Object Lock or the
  key may not delete versions, is `{:ok, {:kept, :locked_or_refused}}`: the
  other older versions are still tried, the current version is left, and
  with it the object stays in the listing, to be tried again on a later
  pass. It is never reported as deleted, and no request here carries a
  governance-bypass header. A refused delete is not retried.

  ## A store or key without the versions call

    * The store has no such call (`NotImplemented`, `MethodNotAllowed`, or a
      plain object listing in answer): asked once, not retried, and the file
      is deleted as before, with one `DeleteObject`.
    * The key may not list versions (`AccessDenied`, the policy this guide
      documented before): the same `DeleteObject`. When its answer carries
      `x-amz-delete-marker: true` or a version id, the bucket is versioned
      and the versions are still there: `{:ok, :versions_remain}`.
    * That `DeleteObject` refused (a key with no delete permission):
      `{:ok, {:kept, :delete_refused}}`.

  Either is remembered for the rest of the retention pass
  (`KilnCMS.Backups.Destination.Pass`), so a pass asks once, not once per
  file. Only "delete as before" is ever remembered, so nothing planted
  there can widen what is deleted.

  ## An empty versions listing

  A listing with no entry for the key means the file is gone, and a `HEAD`
  confirms it. When the object is still there, the listing is not telling
  the truth about this bucket, and a `DeleteObject` could add a marker over
  versions it didn't show: the file is left,
  `{:ok, {:kept, :unlisted_version}}`.

  Any other failure, a listing that can't be read, and one that doesn't end
  are errors, with nothing more deleted.
  """

  alias KilnCMS.Backups.Destination.Pass
  alias KilnCMS.Backups.Destination.S3.{Client, Errors, Xml}
  alias KilnCMS.Backups.Destination.S3.Errors.Error

  @page 1_000
  @max_pages 50

  @typedoc "Why the store kept a file retention chose."
  @type kept :: :locked_or_refused | :delete_refused | :unlisted_version

  @type result ::
          :ok
          | {:ok, :versions_remain}
          | {:ok, {:kept, kept()}}
          | {:error, Error.t() | :deadline | String.t()}

  @doc "The reasons `prune/3` may keep a file for."
  @spec kept_reasons() :: [kept()]
  def kept_reasons, do: [:locked_or_refused, :delete_refused, :unlisted_version]

  @doc """
  Deletes the object `key` and its versions. See the moduledoc. `pass` is
  the retention pass's memo, or `nil`.
  """
  @spec prune(Client.t(), String.t(), Pass.t() | nil) :: result()
  def prune(%Client{} = client, key, pass) when is_binary(key) and key != "" do
    case versions(client, key, pass) do
      {:ok, []} -> unlisted(client, key)
      {:ok, entries} -> delete_versions(client, key, entries)
      :plain -> plain(client, key)
      {:error, _reason} = error -> error
    end
  end

  ## Listing

  defp versions(client, key, pass) do
    case Pass.get(pass, memo(client)) do
      {:ok, :plain} ->
        :plain

      _none_or_anything_else ->
        with :plain <- list(client, key) do
          Pass.put(pass, memo(client), :plain)
          :plain
        end
    end
  end

  defp memo(client), do: {:s3_plain_delete, client.endpoint}

  # `{:ok, entries}` of this key, `:plain` when the store or the key has no
  # versions listing, or an error.
  defp list(client, key) do
    case pages(client, key, nil, [], 0) do
      {:error, :not_versions} -> :plain
      {:error, %Error{} = error} -> if no_listing?(error), do: :plain, else: {:error, error}
      other -> other
    end
  end

  # Only a store with no such call, or a key denied it. Any other refusal
  # (a proxy's `400`, say) stays an error: one stray answer must not turn a
  # whole pass on a locked bucket into plain deletes, each adding a marker.
  defp no_listing?(error), do: Errors.unsupported?(error) or Errors.denied?(error)

  defp pages(_client, _key, _marker, _acc, page) when page >= @max_pages,
    do: {:error, "the listing of the file's versions did not end after #{@max_pages} pages"}

  defp pages(client, key, marker, acc, page) do
    query =
      [{"versions", ""}, {"prefix", key}, {"max-keys", Integer.to_string(@page)}] ++
        marker_query(marker)

    with {:ok, %{body: body}} <-
           Client.call_once_refused(client, &no_listing?/1, :list_versions, :get, "", query),
         {:ok, entries, next} <- read(body) do
      acc = acc ++ Enum.filter(entries, &(&1.key == key))

      case next do
        nil ->
          {:ok, acc}

        # Resuming after the key would skip the rest of its versions.
        {^key, ""} ->
          {:error, "the listing of the file's versions stopped partway without saying where"}

        next ->
          pages(client, key, next, acc, page + 1)
      end
    end
  end

  defp marker_query(nil), do: []
  defp marker_query({key, ""}), do: [{"key-marker", key}]
  defp marker_query({key, version}), do: [{"key-marker", key}, {"version-id-marker", version}]

  defp read(body) do
    case Xml.list_versions(body) do
      {:ok, entries, next} -> {:ok, entries, next}
      {:error, :not_versions} = other -> other
      {:error, :malformed} -> {:error, "the listing of the file's versions couldn't be read"}
    end
  end

  ## Deleting

  defp delete_versions(client, key, entries) do
    {current, others} = Enum.split_with(entries, & &1.latest?)

    with {:ok, :all} <- delete_each(client, key, others),
         {:ok, :all} <- delete_each(client, key, current) do
      confirm(client, key)
    else
      {:ok, :some_kept} -> {:ok, {:kept, :locked_or_refused}}
      {:error, _reason} = error -> error
    end
  end

  defp delete_each(client, key, entries) do
    Enum.reduce_while(entries, {:ok, :all}, fn entry, {:ok, so_far} ->
      case delete_version(client, key, entry.version_id) do
        :ok -> {:cont, {:ok, so_far}}
        :kept -> {:cont, {:ok, :some_kept}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp delete_version(client, key, version_id) do
    query = [{"versionId", version_id}]

    case Client.call_once_refused(client, &kept?/1, :delete_version, :delete, key, query) do
      {:ok, _response} -> :ok
      {:error, %Error{class: :not_found}} -> :ok
      {:error, %Error{} = error} -> if kept?(error), do: :kept, else: {:error, error}
      {:error, _deadline} = error -> error
    end
  end

  defp kept?(error), do: Errors.refused?(error) or Errors.unsupported?(error)

  # Whatever the listing said before, what it says now decides.
  defp confirm(client, key) do
    case list(client, key) do
      {:ok, []} -> :ok
      {:ok, _still_there} -> {:ok, :versions_remain}
      :plain -> {:ok, :versions_remain}
      {:error, _reason} = error -> error
    end
  end

  defp unlisted(client, key) do
    case Client.call(client, :head_object, :head, key) do
      {:error, %Error{class: :not_found}} -> :ok
      {:ok, _head} -> {:ok, {:kept, :unlisted_version}}
      {:error, _reason} = error -> error
    end
  end

  # Today's request, to the letter: an unversioned bucket, and a key with
  # the permissions documented before #3918, see nothing new after the one
  # listing they declined.
  defp plain(client, key) do
    case Client.call_once_refused(client, &Errors.denied?/1, :delete_object, :delete, key) do
      {:ok, response} ->
        if marker_added?(response), do: {:ok, :versions_remain}, else: :ok

      {:error, %Error{class: :not_found}} ->
        :ok

      {:error, %Error{} = error} ->
        if Errors.denied?(error), do: {:ok, {:kept, :delete_refused}}, else: {:error, error}

      {:error, _deadline} = error ->
        error
    end
  end

  # A versioned bucket answers a delete without a version id by naming the
  # marker it added. `null` is the id of "no version".
  defp marker_added?(response) do
    Client.header(response, "x-amz-delete-marker") == "true" or
      Client.header(response, "x-amz-version-id") not in [nil, "", "null"]
  end
end
