defmodule KilnCMS.Backups.Destination.Webdav.Files do
  @moduledoc """
  The file operations a WebDAV destination is made of (#2222), over a
  `KilnCMS.Backups.Destination.Webdav.Client`.

  ## Folders

  `ensure_dir/3` asks `PROPFIND` (`Depth: 0`) from the folder wanted upward
  until a folder answers, then makes the missing ones (`MKCOL`) downward
  from there only. A folder that answered is never made, so a server whose
  levels above its WebDAV root answer `403`, `404` or `501` (most of them)
  is never asked to make one of those.

  ## Names

  Every URL is built from the settings and checked names
  (`KilnCMS.Backups.Destination.Webdav.Target`), never from a listing. A
  listing's `href`s are only compared: an entry counts when its decoded
  path is the listed folder's own path and one name more, and that name is
  a whole backup file (`KilnCMS.Backups.Destination.RemotePath.listed_name?/1`).

  A folder of the base path the server already has in another Unicode
  composition is used under its own spelling (`resolve_base/2`, as SFTP's
  `KilnCMS.Backups.Destination.Sftp.Files.resolve_base/2` does, #3426).
  """

  alias KilnCMS.Backups.Destination.RemotePath
  alias KilnCMS.Backups.Destination.Sftp.Files, as: SftpFiles
  alias KilnCMS.Backups.Destination.Webdav.{Client, Errors, Target, Xml}
  alias KilnCMS.Backups.Destination.Webdav.Errors.Error

  @xml [{"content-type", "application/xml; charset=utf-8"}]

  @doc """
  `PROPFIND` of `url` at `depth` (0 or 1): `{:ok, entries}`, `:absent` on a
  `404`, or `{:error, reason}`.
  """
  @spec propfind(Client.t(), String.t(), 0 | 1) ::
          {:ok, [Xml.entry()]} | :absent | {:error, term()}
  def propfind(client, url, depth) do
    case Client.call(client, :propfind, url,
           headers: [{"depth", Integer.to_string(depth)} | @xml],
           body: Xml.propfind_body()
         ) do
      {:ok, %{status: 207, body: body}} ->
        case Xml.multistatus(body) do
          {:ok, entries} -> {:ok, entries}
          {:error, :malformed} -> {:error, "the server's folder listing couldn't be read"}
        end

      # A plain web server answers `PROPFIND` like a `GET`: a `200` page.
      {:ok, %{status: status}} ->
        {:error,
         {:permanent,
          "the URL doesn't answer WebDAV (HTTP #{status} to PROPFIND, not 207); check the URL"}}

      {:error, %Error{class: :not_found}} ->
        :absent

      {:error, _reason} = error ->
        error
    end
  end

  # What a `Depth: 0` answer says of the one thing asked about: the entry
  # whose href is the URL's own path, or, failing that, the only one.
  defp self_entry(entries, segments) do
    Enum.find(entries, &(href_is?(&1.href, segments) == :self)) ||
      case entries do
        [only] -> only
        _other -> nil
      end
  end

  @doc """
  `target` with each base folder spelled as the server already has it
  (#3426). A path is stored in NFC, but a folder made on macOS or by some
  NAS software is often in NFD: the same name in other bytes. A base that
  answers as stored, or one of plain ASCII, is used as it is. Otherwise the
  deepest folder that answers is found, and each missing folder with
  non-ASCII letters below it is looked for among its parent's entries
  (`PROPFIND`, `Depth: 1`) by NFC: exactly one is used under its own
  spelling; none leaves the stored spelling, for `ensure_dir/3` to make;
  more than one is a permanent error. So is a parent the account can't list
  (#4040, as SFTP's since #3766): another spelling may be there unseen, and
  making the stored one would make its twin.
  """
  @spec resolve_base(Client.t(), Target.t()) :: {:ok, Target.t()} | {:error, term()}
  def resolve_base(client, %Target{segments: segments} = target) do
    if Enum.all?(segments, &ascii?/1) do
      {:ok, target}
    else
      with {:ok, found} <- deepest(client, target, base_chain(segments)),
           {:ok, resolved} <- respell_from(client, target, found, segments) do
        {:ok, %{target | segments: resolved}}
      end
    end
  end

  # Nothing answers: kept as stored; `ensure_dir/3` says so, and makes nothing.
  defp respell_from(_client, _target, :none, segments), do: {:ok, segments}

  defp respell_from(client, target, found, segments),
    do: respell(client, target, Enum.take(segments, found), found, segments)

  # From `known` (resolved, answering) down: each missing segment looked up
  # by NFC among its parent's entries while one is found.
  defp respell(_client, _target, known, at, segments) when at >= length(segments),
    do: {:ok, known}

  defp respell(client, target, known, at, segments) do
    segment = Enum.at(segments, at)
    rest = Enum.drop(segments, at + 1)

    with false <- ascii?(segment),
         {:ok, names} <- child_names(client, target, known, segment),
         {:ok, spelling} <- SftpFiles.spelling(names, segment) do
      deeper(client, target, known ++ [spelling], at + 1, segments)
    else
      {:error, _reason} = error -> error
      _missing -> {:ok, known ++ [segment | rest]}
    end
  end

  defp deeper(_client, _target, known, at, segments) when at >= length(segments),
    do: {:ok, known}

  defp deeper(client, target, known, at, segments) do
    path = known ++ [Enum.at(segments, at)]

    case folder(client, target, path) do
      :collection -> deeper(client, target, path, at + 1, segments)
      :absent -> respell(client, target, known, at, segments)
      {:error, _reason} = error -> error
      _other -> {:ok, known ++ Enum.drop(segments, at)}
    end
  end

  # The folders directly in `parent`, where `segment` isn't as stored. Never
  # "no other spelling" when the parent can't be listed: that it isn't there
  # under the stored one is all that is known (#4040). Said with SFTP's
  # advice when that is why; what may pass (a server error, a dropped
  # connection, a listing that couldn't be read) stays worth retrying.
  defp child_names(client, target, parent, segment) do
    case propfind(client, Target.path_url(target, parent), 1) do
      {:ok, entries} ->
        folder_names(entries, parent, segment)

      {:error, %Error{status: status}} when status in [403, 405, 501] ->
        {:error, {:permanent, SftpFiles.unlisted(segment)}}

      # It answered a moment ago.
      :absent ->
        {:error, SftpFiles.unlisted(segment)}

      # A listing that couldn't be read.
      {:error, message} when is_binary(message) ->
        {:error, SftpFiles.unlisted(segment)}

      {:error, reason} ->
        {:error, looking_for(segment, reason)}
    end
  end

  defp looking_for(segment, reason),
    do: Errors.step("looking for the folder #{inspect(segment)}", reason)

  # A listing that doesn't name the folder asked about is of some other path
  # (as `children/3` reads it): not a look at what is in this one. Files
  # count too: one that reads the same is in the way, not "none".
  defp folder_names(entries, parent, segment) do
    if Enum.any?(entries, &(href_is?(&1.href, parent) == :self)) do
      {:ok,
       for %{href: href} <- entries, {:child, name} <- [href_is?(href, parent)] do
         name
       end}
    else
      {:error,
       looking_for(
         segment,
         {:permanent, "the server's listing names other paths than the folder's"}
       )}
    end
  end

  defp ascii?(segment), do: segment =~ ~r/\A[\x00-\x7f]*\z/

  @doc """
  The base folder and `subdir` under it, made where missing: `{:ok, url}`,
  the subfolder's URL. See the moduledoc.
  """
  @spec ensure_dir(Client.t(), Target.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def ensure_dir(client, target, subdir) do
    chain = Target.ancestors(target) ++ [target.segments ++ [subdir]]

    case deepest(client, target, chain) do
      {:ok, :none} ->
        {:error,
         {:permanent,
          "no folder on the URL's path answers WebDAV, not even the server's root; " <>
            "check the URL"}}

      {:ok, found} ->
        with :ok <- make_below(client, target, chain, found) do
          {:ok, Target.collection_url(target, [subdir])}
        end

      {:error, _reason} = error ->
        error
    end
  end

  # The index in `chain` (folder segment lists, root first) of the deepest
  # folder that answers, walking up from the last, or `:none` when every
  # level up to the server's root answers `404`: a mistyped WebDAV root,
  # where nothing may be made. A level that answers anything but `404`
  # above the folder wanted ends the walk there (a level above the WebDAV
  # root may answer `403` or `501`); at the folder wanted itself, only a
  # folder or a `404` goes on.
  defp deepest(client, target, chain) do
    last = length(chain) - 1

    Enum.reduce_while(last..0//-1, {:ok, :none}, fn at, acc ->
      path = Enum.at(chain, at)
      walk(folder(client, target, path), at, at == last, path, acc)
    end)
    |> case do
      {:error, {:permanent, _message}} = error -> error
      {:error, reason} -> {:error, Errors.step("reading the folder", reason)}
      found -> found
    end
  end

  # One level of `deepest/3`'s walk up: what `folder/3` answered at `at`.
  defp walk(:collection, at, _wanted?, _path, _acc), do: {:halt, {:ok, at}}
  defp walk(:absent, _at, _wanted?, _path, acc), do: {:cont, acc}
  defp walk(:file, _at, _wanted?, path, _acc), do: {:halt, {:error, not_a_folder(path)}}
  defp walk({:error, _reason} = error, _at, true, _path, _acc), do: {:halt, error}
  defp walk({:error, %Error{status: 401}} = error, _at, _wanted?, _path, _acc), do: {:halt, error}

  defp walk({:error, %Error{class: :permanent}}, at, _wanted?, _path, _acc),
    do: {:halt, {:ok, at}}

  defp walk({:error, _reason} = error, _at, _wanted?, _path, _acc), do: {:halt, error}

  # The base's own folders, root first, for `resolve_base/2`.
  defp base_chain(segments), do: [[] | Enum.scan(segments, [], &(&2 ++ [&1]))]

  defp folder(client, target, path) do
    case propfind(client, Target.path_url(target, path), 0) do
      {:ok, entries} ->
        case self_entry(entries, path) do
          %{collection?: true} -> :collection
          %{} -> :file
          nil -> {:error, "the server's folder listing couldn't be read"}
        end

      :absent ->
        :absent

      {:error, _reason} = error ->
        error
    end
  end

  defp make_below(client, target, chain, found) do
    chain
    |> Enum.drop(found + 1)
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case mkcol(client, target, path) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # `201` made; `405` already there (another call made it meanwhile), once
  # a `PROPFIND` shows a folder; `409` its parent is missing, which the
  # walk up found answering: nothing more is made.
  defp mkcol(client, target, path) do
    what = "creating the folder #{display(path)}"

    case Client.call(client, :mkcol, Target.path_url(target, path), expect: [405, 409]) do
      {:ok, %{status: 405}} ->
        case folder(client, target, path) do
          :collection -> :ok
          :file -> {:error, not_a_folder(path)}
          _other -> {:error, {:permanent, "#{what}: the server doesn't allow it (HTTP 405)"}}
        end

      {:ok, %{status: 409}} ->
        {:error,
         {:permanent, "#{what}: the server says the folder above it is missing (HTTP 409)"}}

      {:ok, _made} ->
        :ok

      {:error, reason} ->
        {:error, Errors.step(what, reason)}
    end
  end

  defp not_a_folder(path), do: {:permanent, "#{display(path)} on the server is not a folder"}

  defp display([]), do: "/"
  defp display(path), do: "/" <> Enum.join(path, "/")

  @doc """
  Whether `href` (a listing's) is the folder `segments` itself (`:self`),
  a name directly in it (`{:child, name}`), or neither (`:other`). Compared
  decoded and in NFC: only ever compared, never followed.
  """
  @spec href_is?(String.t(), [String.t()]) :: :self | {:child, String.t()} | :other
  def href_is?(href, segments) do
    want = Enum.map(segments, &nfc/1)

    case Target.href_segments(href) do
      {:ok, got} ->
        case Enum.map(got, &nfc/1) do
          ^want -> :self
          normalized -> child(normalized, got, want)
        end

      :error ->
        :other
    end
  end

  defp child(normalized, got, want) do
    if length(got) == length(want) + 1 and List.starts_with?(normalized, want),
      do: {:child, List.last(got)},
      else: :other
  end

  defp nfc(name) do
    case :unicode.characters_to_nfc_binary(name) do
      normalized when is_binary(normalized) -> normalized
      _error -> name
    end
  end

  @doc """
  The entries directly in `subdir` (`Depth: 1`), every one: `%{name,
  bytes, mtime, collection?}`, the folder itself left out. A missing
  `subdir` is none; one that is not a folder is refused.
  """
  @spec entries(Client.t(), Target.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def entries(client, target, subdir) do
    path = target.segments ++ [subdir]

    case propfind(client, Target.collection_url(target, [subdir]), 1) do
      {:ok, entries} ->
        children(entries, path, subdir)

      :absent ->
        {:ok, []}

      {:error, reason} ->
        {:error, Errors.step("listing #{subdir}", reason)}
    end
  end

  # An answer that names entries but not the folder asked about is about
  # some other path (a proxy or rewrite in between): nothing in it is
  # trusted as this folder's, and it is not read as empty either.
  defp children([], _path, _subdir), do: {:ok, []}

  defp children(entries, path, subdir) do
    case Enum.find(entries, &(href_is?(&1.href, path) == :self)) do
      %{collection?: false} ->
        {:error, {:permanent, "#{subdir} on the server is not a folder"}}

      nil ->
        {:error,
         {:permanent,
          "listing #{subdir}: the server's listing names other paths than the folder's"}}

      _folder ->
        {:ok,
         entries
         |> Enum.flat_map(fn entry ->
           case href_is?(entry.href, path) do
             {:child, name} -> [Map.put(entry, :name, name)]
             _self_or_other -> []
           end
         end)
         |> Enum.uniq_by(& &1.name)}
    end
  end

  @doc """
  The whole backup files in `subdir`: those with names a listing may answer
  (`RemotePath.listed_name?/1`). A missing `subdir` is none.

  One of them without a size, or that is a folder, fails the listing. Left
  out, its backup would be judged by its other files: a rescan would record
  half of it as whole, for good (#3838).
  """
  @spec list(Client.t(), Target.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def list(client, target, subdir) do
    with {:ok, entries} <- entries(client, target, subdir) do
      files = Enum.filter(entries, &RemotePath.listed_name?(&1.name))

      case Enum.find(files, &(&1.collection? or is_nil(&1.bytes))) do
        nil ->
          {:ok,
           files
           |> Enum.map(&%{subdir: subdir, name: &1.name, bytes: &1.bytes, mtime: &1.mtime})
           |> Enum.sort_by(& &1.name)}

        %{collection?: true, name: name} ->
          {:error, {:permanent, "#{subdir}/#{name} on the server is a folder, not a file"}}

        %{name: name} ->
          {:error, {:permanent, "the server doesn't tell the size of #{subdir}/#{name}"}}
      end
    end
  end

  @doc """
  What is at `url` (a file's, `segments` its path): `{:ok, bytes}` for a
  file (`nil` when the server doesn't say its size), `:absent`, or
  `{:error, reason}` (a folder is refused) about `what`.
  """
  @spec stat(Client.t(), String.t(), [String.t()], String.t()) ::
          {:ok, non_neg_integer() | nil} | :absent | {:error, term()}
  def stat(client, url, segments, what) do
    case propfind(client, url, 0) do
      {:ok, entries} ->
        case self_entry(entries, segments) do
          %{collection?: false, bytes: bytes} ->
            {:ok, bytes}

          %{collection?: true} ->
            {:error, {:permanent, "#{what} on the server is a folder, not a file"}}

          nil ->
            {:error, "the server's answer about #{what} couldn't be read"}
        end

      :absent ->
        :absent

      {:error, reason} ->
        {:error, Errors.step("reading #{what}", reason)}
    end
  end

  @doc """
  `url`, a file of `size` bytes, read into the local file `to` and hashed:
  `{:ok, sha256_hex}`. More or fewer bytes than `size` is an error, and
  `to` is removed with it.
  """
  # `to` is the core caller's own local path; nothing of the server's names it.
  # sobelow_skip ["Traversal.FileModule"]
  @spec download(Client.t(), String.t(), non_neg_integer(), Path.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def download(client, url, size, to, what) do
    case File.open(to, [:write, :binary, :raw]) do
      {:ok, io} ->
        result =
          try do
            read(client, url, size, what, fn -> restart(io) end)
          after
            File.close(io)
          end

        with {:error, _reason} = error <- result do
          File.rm(to)
          error
        end

      {:error, reason} ->
        {:error, "couldn't write #{to}: #{inspect(reason)}"}
    end
  end

  # A retried read writes the file again from its first byte.
  defp restart(io) do
    {:ok, 0} = :file.position(io, :bof)
    :ok = :file.truncate(io)
    fn data -> :file.write(io, data) end
  end

  @doc "The sha256 of `url`, a file of `size` bytes, read in full."
  @spec hash(Client.t(), String.t(), non_neg_integer(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def hash(client, url, size, what),
    do: read(client, url, size, what, fn -> fn _data -> :ok end end)

  # Streamed, hashed and counted as it arrives, never more than `size`
  # bytes taken. `sink` makes each attempt's writer, from the first byte.
  defp read(client, url, size, what, sink) do
    case Client.retry(client, fn -> read_once(client, url, size, sink.()) end) do
      {:ok, digest} -> {:ok, digest}
      {:error, reason} -> {:error, Errors.step("reading #{what}", reason)}
    end
  end

  # The chunks arrive in this process (`Req`'s `into:` over HTTP/1), so
  # the count and the hash are kept in its dictionary for this one read.
  defp read_once(client, url, size, write) do
    key = {__MODULE__, make_ref()}
    Process.put(key, {0, :crypto.hash_init(:sha256)})

    into = fn data ->
      {got, sha} = Process.get(key)
      got = got + byte_size(data)

      if got > size do
        {:error, %Error{class: :permanent, message: "the server sent more than its size"}}
      else
        Process.put(key, {got, :crypto.hash_update(sha, data)})
        write.(data)
      end
    end

    try do
      with {:ok, _response} <- Client.request(client, :get, url, into: into) do
        case Process.get(key) do
          {^size, sha} ->
            {:ok, sha |> :crypto.hash_final() |> Base.encode16(case: :lower)}

          {got, _sha} ->
            {:error,
             %Error{
               class: :transient,
               message: "it is shorter than the server said (#{got} of #{size} bytes)"
             }}
        end
      end
    after
      Process.delete(key)
    end
  end

  @doc "Deletes `url`, a file: `:ok` when it is gone (a `404` too)."
  @spec delete(Client.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete(client, url, what) do
    with :gone <- delete_or_gone(client, url, what), do: :ok
  end

  @doc "`delete/3`, but a `404` is `:gone`: the caller decides what that proves."
  @spec delete_or_gone(Client.t(), String.t(), String.t()) :: :ok | :gone | {:error, term()}
  def delete_or_gone(client, url, what) do
    case Client.call(client, :delete, url) do
      {:ok, _response} -> :ok
      {:error, %Error{class: :not_found}} -> :gone
      {:error, reason} -> {:error, Errors.step("deleting #{what}", reason)}
    end
  end

  @doc """
  `:ok` while `subdir` is a folder on the server. A backup file that
  answers `404` counts as deleted only then (#4041): with the base folder
  renamed or its volume unmounted, every path under it answers `404`.
  `what` is the file asked about.
  """
  @spec subdir_present(Client.t(), Target.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def subdir_present(client, target, subdir, what) do
    case propfind(client, Target.collection_url(target, [subdir]), 0) do
      {:ok, entries} ->
        case self_entry(entries, target.segments ++ [subdir]) do
          %{collection?: true} -> :ok
          %{collection?: false} -> {:error, SftpFiles.folder_gone(subdir, what)}
          nil -> {:error, "the server's answer about #{subdir} couldn't be read"}
        end

      :absent ->
        {:error, SftpFiles.folder_gone(subdir, what)}

      {:error, reason} ->
        {:error, Errors.step("reading #{subdir}", reason)}
    end
  end
end
