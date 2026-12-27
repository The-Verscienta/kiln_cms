defmodule KilnCMS.Backups.Destination.Sftp.Files do
  @moduledoc """
  The file operations an SFTP destination is made of (#2222), on an open
  `KilnCMS.Backups.Destination.Sftp.Session`.

  ## Symbolic links

  The `db` and `media` subdirectories, a backup file and a temporary
  `.partial` must each be what they claim, never a symbolic link: a link
  there could make a listing, a delete or a write reach a file Kiln never
  put there. The operator's own base path is not checked: a NAS often routes
  its shares through links, and that path is theirs, not the form's.
  Every check is an `lstat`; a link found is refused, and the operation says
  so rather than following it.

  ## Message sizes

  Every write is at most 128 KiB, and every read asks for at most 128 KiB
  and loops on a short answer: OpenSSH's `sftp-server` ends the session on a
  message over 256 KiB and answers a read with at most about as much.
  """

  alias KilnCMS.Backups.Destination.RemotePath
  alias KilnCMS.Backups.Destination.Sftp.{Errors, Session, Target}

  @io_bytes 128 * 1024

  @doc "The largest single read or write sent, in bytes."
  @spec io_bytes() :: pos_integer()
  def io_bytes, do: @io_bytes

  @doc """
  What `path` is, without following a link: `{:ok, %File.Stat{}}`, `:absent`
  or `{:error, reason}`.
  """
  @spec lstat(Session.t(), String.t(), String.t()) ::
          {:ok, File.Stat.t()} | :absent | {:error, term()}
  def lstat(session, path, what) do
    case Session.sftp(session, :read_link_info, [String.to_charlist(path)]) do
      {:ok, info} -> {:ok, File.Stat.from_record(info)}
      {:error, :no_such_file} -> :absent
      {:error, :no_such_path} -> :absent
      {:error, reason} -> {:error, Errors.op(:read, what, reason)}
    end
  end

  @doc """
  `target` with each base folder spelled as the server already has it
  (#3426). A path is stored in composed Unicode form (NFC), but a folder
  made on macOS or by some NAS software is often in decomposed form (NFD):
  the same name in other bytes, which a server comparing names byte for
  byte (most Linux file systems) treats as another folder.

  A folder that answers under the stored spelling is used as it is, and a
  plain-ASCII one is never looked up. One that doesn't is looked for among
  its parent's entries by NFC: exactly one entry that reads the same is
  used under its own spelling, so no twin is made beside it; none leaves
  the stored spelling, for `ensure_dir/3` to create; more than one is a
  permanent error, since the app can't tell which is meant. So is a parent
  the account can't list (#3766): another spelling may be there unseen, and
  creating the stored one would make its twin. Once a folder is missing,
  nothing below it is looked up.

  Every call resolves the base this way before it builds a path, so a
  listing, a read and a delete find what a send wrote. A retention pass
  resolves it once, with its listing, and its deletes use that spelling
  (`KilnCMS.Backups.Destination.Sftp.delete/3`, #3765).
  """
  @spec resolve_base(Session.t(), Target.t()) :: {:ok, Target.t()} | {:error, term()}
  def resolve_base(session, %Target{segments: segments} = target) do
    if ascii_base?(target) do
      {:ok, target}
    else
      with {:ok, resolved} <- resolve(session, "", segments, []),
           do: {:ok, %{target | segments: resolved}}
    end
  end

  @doc """
  Whether no folder of `target`'s base can have another spelling: every
  segment is plain ASCII, so `resolve_base/2` asks the server nothing.
  """
  @spec ascii_base?(Target.t()) :: boolean()
  def ascii_base?(%Target{segments: segments}), do: Enum.all?(segments, &ascii?/1)

  @doc """
  Whether `resolved` is `target`'s base in the server's spelling: as many
  folders, each the stored one in some Unicode composition. What a retention
  pass remembered (`KilnCMS.Backups.Destination.Pass`) is used only when
  this holds, so nothing remembered can name another place.
  """
  @spec spelling_of?(term(), Target.t()) :: boolean()
  def spelling_of?(resolved, %Target{segments: segments}) when is_list(resolved) do
    length(resolved) == length(segments) and
      Enum.all?(Enum.zip(resolved, segments), fn {name, segment} ->
        is_binary(name) and nfc(name) == segment
      end)
  end

  def spelling_of?(_resolved, _target), do: false

  @doc """
  Whether `target`'s base folder answers under the spelling it has: `true`,
  `false`, or `{:error, reason}` when the server can't say. One stat,
  following links as every look at the base does.
  """
  @spec base_present?(Session.t(), Target.t()) :: boolean() | {:error, term()}
  def base_present?(session, %Target{} = target), do: present?(session, Target.base(target))

  defp resolve(_session, _parent, [], acc), do: {:ok, Enum.reverse(acc)}

  defp resolve(session, parent, [segment | rest] = segments, acc) do
    path = parent <> "/" <> segment

    case present?(session, path) do
      true -> resolve(session, path, rest, [segment | acc])
      false -> look_up(session, parent, segments, acc)
      {:error, _reason} = error -> error
    end
  end

  # Only a folder with non-ASCII characters can have another spelling.
  # Missing as written and under no other spelling, it and everything
  # below it are left as stored, for `ensure_dir/3` to create.
  defp look_up(session, parent, [segment | rest] = segments, acc) do
    with false <- ascii?(segment),
         {:ok, names} <- parent_names(session, parent, segment),
         {:ok, spelling} <- spelling(names, segment) do
      resolve(session, parent <> "/" <> spelling, rest, [spelling | acc])
    else
      {:error, _reason} = error -> error
      _missing -> {:ok, Enum.reverse(acc, segments)}
    end
  end

  defp present?(session, path) do
    case Session.sftp(session, :read_file_info, [String.to_charlist(path)]) do
      {:ok, _info} -> true
      {:error, reason} when reason in [:no_such_file, :no_such_path] -> false
      {:error, reason} -> {:error, Errors.op(:read, "reading the path", reason)}
    end
  end

  # Never "no other spelling" when the parent can't be listed (a NAS's
  # volume root often can't be): that it isn't there under the stored one is
  # all that is known. A dropped connection stays worth retrying.
  defp parent_names(session, parent, segment) do
    dir = if parent == "", do: "/", else: parent

    case Session.sftp(session, :list_dir, [String.to_charlist(dir)]) do
      {:ok, names} ->
        {:ok, Enum.map(names, &to_string/1)}

      {:error, reason} when reason in [:permission_denied, :op_unsupported] ->
        {:error, {:permanent, unlisted(segment)}}

      # What some servers answer for a permission too: said the same, but
      # as any other `FAILURE` on a read, retried.
      {:error, :failure} ->
        {:error, unlisted(segment)}

      {:error, reason} ->
        {:error, Errors.op(:read, "looking for the folder #{inspect(segment)}", reason)}
    end
  end

  @doc """
  Why the folder `segment` isn't made under a parent that can't be listed,
  and what to do (#3766): said by the WebDAV destination too (#4040). Access
  first, since creating a folder that is there in another spelling is the
  twin this refuses to make.
  """
  @spec unlisted(String.t()) :: String.t()
  def unlisted(segment) do
    "the server has no folder #{inspect(segment)} spelled as Kiln stores it, and the account " <>
      "can't list the folder it belongs in, where one that looks the same may exist in " <>
      "another Unicode form; let the account list that folder, or, only if there is none, " <>
      "create it"
  end

  @doc """
  The one entry of `names` that is `segment` in another Unicode
  composition (NFC compared): `{:ok, name}`, `:none`, or a permanent error
  when there are more than one. See `resolve_base/2`.
  """
  @spec spelling([String.t()], String.t()) ::
          {:ok, String.t()} | :none | {:error, {:permanent, String.t()}}
  def spelling(names, segment) do
    case Enum.filter(names, &(nfc(&1) == segment)) do
      [name] ->
        {:ok, name}

      [] ->
        :none

      _twins ->
        {:error,
         {:permanent,
          "two folders on the server named #{inspect(segment)} differ only in Unicode " <>
            "composition; rename one of them"}}
    end
  end

  # A name that isn't UTF-8 reads as no folder name the path can hold.
  defp nfc(name) do
    case :unicode.characters_to_nfc_binary(name) do
      normalized when is_binary(normalized) -> normalized
      _error_or_incomplete -> nil
    end
  end

  defp ascii?(segment), do: segment =~ ~r/\A[\x00-\x7f]*\z/

  @doc """
  The base directory and `subdir` under it, created where missing. The
  base's own components are created but not inspected (see the moduledoc);
  `subdir` must be a directory, never a link.
  """
  @spec ensure_dir(Session.t(), Target.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def ensure_dir(session, target, subdir) do
    with :ok <- ensure_base(session, target) do
      dir = Target.dir(target, subdir)

      case lstat(session, dir, subdir) do
        {:ok, %File.Stat{type: :directory}} -> {:ok, dir}
        {:ok, %File.Stat{type: :symlink}} -> {:error, link(subdir)}
        {:ok, %File.Stat{}} -> {:error, {:permanent, "#{subdir} on the server is not a folder"}}
        :absent -> make_dir(session, dir, subdir)
        {:error, _reason} = error -> error
      end
    end
  end

  defp ensure_base(session, target) do
    target
    |> Target.base_prefixes()
    |> Enum.reduce_while(:ok, fn dir, :ok ->
      case base_dir(session, dir) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # Followed, not `lstat`ed: the operator's own path may run through links.
  defp base_dir(session, dir) do
    case Session.sftp(session, :read_file_info, [String.to_charlist(dir)]) do
      {:ok, _info} ->
        :ok

      {:error, reason} when reason in [:no_such_file, :no_such_path] ->
        with {:ok, _dir} <- make_dir(session, dir, "the path"), do: :ok

      {:error, reason} ->
        {:error, Errors.op(:read, "reading the path", reason)}
    end
  end

  defp make_dir(session, dir, what) do
    case Session.sftp(session, :make_dir, [String.to_charlist(dir)]) do
      :ok ->
        {:ok, dir}

      {:error, reason} ->
        # Another call may have made it meanwhile.
        case Session.sftp(session, :read_file_info, [String.to_charlist(dir)]) do
          {:ok, _info} -> {:ok, dir}
          _missing -> {:error, Errors.op(:change, "creating #{what}", reason)}
        end
    end
  end

  @doc """
  The whole backup files in `subdir`: those with names a listing may answer
  (`RemotePath.listed_name?/1`). A missing subdirectory is none; a linked
  one is refused. So is one that holds a link, or anything but a regular
  file, under a backup's name: left out, its backup would be judged by its
  other files, and a rescan would record half of it as whole (#3838).
  """
  @spec list(Session.t(), Target.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def list(session, target, subdir) do
    dir = Target.dir(target, subdir)

    case lstat(session, dir, subdir) do
      :absent -> {:ok, []}
      {:ok, %File.Stat{type: :directory}} -> entries(session, dir, subdir)
      {:ok, %File.Stat{type: :symlink}} -> {:error, link(subdir)}
      {:ok, %File.Stat{}} -> {:error, {:permanent, "#{subdir} on the server is not a folder"}}
      {:error, _reason} = error -> error
    end
  end

  defp entries(session, dir, subdir) do
    with {:ok, names} <- names(session, dir, subdir) do
      names
      |> Enum.filter(&RemotePath.listed_name?/1)
      |> Enum.sort()
      |> Enum.reduce_while({:ok, []}, &entry_into(session, dir, subdir, &1, &2))
      |> case do
        {:ok, entries} -> {:ok, Enum.reverse(entries)}
        error -> error
      end
    end
  end

  @doc "The names in `dir` (as strings), or `{:error, reason}`."
  @spec names(Session.t(), String.t(), String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def names(session, dir, subdir) do
    case Session.sftp(session, :list_dir, [String.to_charlist(dir)]) do
      {:ok, names} -> {:ok, Enum.map(names, &to_string/1)}
      {:error, reason} -> {:error, Errors.op(:read, "listing #{subdir}", reason)}
    end
  end

  # A file gone meanwhile is left out.
  defp entry_into(session, dir, subdir, name, {:ok, acc}) do
    case lstat(session, dir <> "/" <> name, "#{subdir}/#{name}") do
      {:ok, %File.Stat{type: :regular} = stat} ->
        {:cont, {:ok, [entry(subdir, name, stat) | acc]}}

      {:error, _reason} = error ->
        {:halt, error}

      :absent ->
        {:cont, {:ok, acc}}

      {:ok, %File.Stat{type: :symlink}} ->
        {:halt, {:error, link("#{subdir}/#{name}")}}

      {:ok, %File.Stat{}} ->
        {:halt, {:error, {:permanent, "#{subdir}/#{name} on the server is not a regular file"}}}
    end
  end

  defp entry(subdir, name, stat),
    do: %{subdir: subdir, name: name, bytes: stat.size, mtime: mtime(stat.mtime)}

  @doc "An SFTP mtime (local time, as OTP gives it) as a UTC `DateTime`."
  @spec mtime(:calendar.datetime() | term()) :: DateTime.t() | nil
  def mtime({{_y, _m, _d}, {_h, _i, _s}} = local) do
    case :calendar.local_time_to_universal_time_dst(local) do
      [utc | _] -> utc |> NaiveDateTime.from_erl!() |> DateTime.from_naive!("Etc/UTC")
      [] -> nil
    end
  rescue
    _error -> nil
  end

  def mtime(_other), do: nil

  @doc """
  `path`, a regular file (never a link), read whole into the local file
  `to` and hashed: `{:ok, sha256_hex}`.
  """
  # `to` is the caller's local download path, not a remote or user-entered one.
  # sobelow_skip ["Traversal.FileModule"]
  @spec download(Session.t(), String.t(), Path.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def download(session, path, to, what) do
    with {:ok, size} <- regular_size(session, path, what),
         {:ok, io} <- open_local(to) do
      result =
        try do
          read_all(session, path, size, what, fn data -> IO.binwrite(io, data) end)
        after
          File.close(io)
        end

      with {:error, _reason} = error <- result do
        File.rm(to)
        error
      end
    end
  end

  # `to` is the core caller's own local path; nothing of the server's names it.
  # sobelow_skip ["Traversal.FileModule"]
  defp open_local(to) do
    case File.open(to, [:write, :binary, :raw]) do
      {:ok, io} -> {:ok, io}
      {:error, reason} -> {:error, "couldn't write #{to}: #{inspect(reason)}"}
    end
  end

  @doc """
  The sha256 of `path`, a regular file of `size` bytes, read in full.
  """
  @spec hash(Session.t(), String.t(), non_neg_integer(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def hash(session, path, size, what), do: read_all(session, path, size, what, fn _ -> :ok end)

  defp regular_size(session, path, what) do
    case lstat(session, path, what) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, %File.Stat{type: :symlink}} -> {:error, link(what)}
      {:ok, %File.Stat{}} -> {:error, "#{what} on the server is not a regular file"}
      :absent -> {:error, "#{what} is not on the server"}
      {:error, _reason} = error -> error
    end
  end

  defp read_all(session, path, size, what, sink) do
    with {:ok, handle} <- open(session, path, [:read, :binary], what) do
      try do
        read_loop(session, handle, 0, size, :crypto.hash_init(:sha256), what, sink)
      after
        Session.sftp(session, :close, [handle])
      end
    end
  end

  defp read_loop(session, handle, at, size, sha, what, sink) when at < size do
    case read_range(session, handle, at, min(@io_bytes, size - at), what) do
      {:ok, data} ->
        with :ok <- sink.(data),
             do:
               read_loop(
                 session,
                 handle,
                 at + byte_size(data),
                 size,
                 :crypto.hash_update(sha, data),
                 what,
                 sink
               )

      {:error, _reason} = error ->
        error
    end
  end

  defp read_loop(session, handle, size, size, sha, what, _sink) do
    # Nothing past the size it had: a file still growing is not this one.
    case Session.sftp(session, :pread, [handle, size, 1]) do
      :eof -> {:ok, sha |> :crypto.hash_final() |> Base.encode16(case: :lower)}
      {:ok, _more} -> {:error, "#{what} grew while it was read"}
      {:error, reason} -> {:error, Errors.op(:read, "reading #{what}", reason)}
    end
  end

  @doc """
  Exactly `length` bytes of `handle` from `at`, looping on short reads (at
  most `io_bytes/0` asked at once). A file that ends first is an error.
  """
  @spec read_range(Session.t(), term(), non_neg_integer(), non_neg_integer(), String.t()) ::
          {:ok, binary()} | {:error, term()}
  def read_range(session, handle, at, length, what),
    do: read_range(session, handle, at, length, what, [])

  defp read_range(_session, _handle, _at, 0, _what, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

  defp read_range(session, handle, at, length, what, acc) do
    case Session.sftp(session, :pread, [handle, at, min(length, @io_bytes)]) do
      {:ok, data} when byte_size(data) > 0 and byte_size(data) <= length ->
        read_range(session, handle, at + byte_size(data), length - byte_size(data), what, [
          data | acc
        ])

      {:ok, _data} ->
        {:error, "#{what}: the server sent a different part of the file than was asked for"}

      :eof ->
        {:error, "#{what} is shorter than the server said"}

      {:error, reason} ->
        {:error, Errors.op(:read, "reading #{what}", reason)}
    end
  end

  @doc "Opens `path` with OTP's `modes`."
  @spec open(Session.t(), String.t(), [atom()], String.t()) :: {:ok, term()} | {:error, term()}
  def open(session, path, modes, what) do
    op = if :write in modes, do: :write, else: :read

    case Session.sftp(session, :open, [String.to_charlist(path), modes]) do
      {:ok, handle} -> {:ok, handle}
      {:error, reason} -> {:error, Errors.op(op, "opening #{what}", reason)}
    end
  end

  @doc """
  Removes `path`: a regular file, never a link (refused) or anything else.
  A file already gone is `:ok`.
  """
  @spec delete(Session.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete(session, path, what) do
    with :gone <- delete_or_gone(session, path, what), do: :ok
  end

  @doc """
  Removes the backup file `name` in `subdir`, as `delete/3` does, but one
  already gone is `:ok` only while `subdir` is still a folder on the server
  (#4041). When the base folder was renamed or its volume unmounted, every
  path under it answers "no such file": that is no proof the file was
  deleted, and retention must not record it as pruned.
  """
  @spec delete_in(Session.t(), Target.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def delete_in(session, target, subdir, name) do
    with {:ok, _how} <- delete_in_told(session, target, subdir, name), do: :ok
  end

  @doc """
  `delete_in/4`, saying which it was: `{:ok, :deleted}` when this call
  removed the file, `{:ok, :gone}` when it was not there (and its folder
  was). A retention pass that used a remembered spelling of the base checks
  a `:gone` against the server before it believes it (#3765).
  """
  @spec delete_in_told(Session.t(), Target.t(), String.t(), String.t()) ::
          {:ok, :deleted | :gone} | {:error, term()}
  def delete_in_told(session, target, subdir, name) do
    what = "#{subdir}/#{name}"

    with :ok <- subdir_not_linked(session, target, subdir),
         :gone <- delete_or_gone(session, Target.file(target, subdir, name), what),
         :ok <- subdir_present(session, target, subdir, what) do
      {:ok, :gone}
    else
      :ok -> {:ok, :deleted}
      {:error, _reason} = error -> error
    end
  end

  defp delete_or_gone(session, path, what) do
    case lstat(session, path, what) do
      {:ok, %File.Stat{type: :regular}} ->
        case Session.sftp(session, :delete, [String.to_charlist(path)]) do
          :ok -> :ok
          {:error, reason} when reason in [:no_such_file, :no_such_path] -> :gone
          {:error, reason} -> {:error, Errors.op(:change, "deleting #{what}", reason)}
        end

      {:ok, %File.Stat{type: :symlink}} ->
        {:error, link(what)}

      {:ok, %File.Stat{}} ->
        {:error, "#{what} on the server is not a regular file; it was left alone"}

      :absent ->
        :gone

      {:error, _reason} = error ->
        error
    end
  end

  # Checked after the file answered "gone", so a folder that vanished
  # between the two is caught.
  defp subdir_present(session, target, subdir, what) do
    case lstat(session, Target.dir(target, subdir), subdir) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, %File.Stat{type: :symlink}} -> {:error, link(subdir)}
      {:error, _reason} = error -> error
      _absent_or_not_a_folder -> {:error, folder_gone(subdir, what)}
    end
  end

  @doc "Why a file that answers \"gone\" is not counted as deleted: its folder is gone too."
  @spec folder_gone(String.t(), String.t()) :: String.t()
  def folder_gone(subdir, what),
    do:
      "the #{subdir} folder is no longer on the server (renamed, or its volume unmounted?), " <>
        "so #{what} was not counted as deleted"

  @doc "Removes `path` with no check: a path this call made itself."
  @spec remove(Session.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def remove(session, path, what) do
    case Session.sftp(session, :delete, [String.to_charlist(path)]) do
      :ok -> :ok
      {:error, reason} when reason in [:no_such_file, :no_such_path] -> :ok
      {:error, reason} -> {:error, Errors.op(:change, "deleting #{what}", reason)}
    end
  end

  @doc """
  Moves `from`, a file of `bytes` bytes, over `to`. A server with
  `posix-rename@openssh.com` (OpenSSH) replaces `to` in one step, which OTP
  uses when it is offered; one without refuses an existing `to`. `to` is
  then removed (a regular file only) and the rename made again, but only
  once `from` is checked to be still there, a regular file of `bytes`:
  a refusal for any other reason (`from` gone or replaced) never costs the
  file already in place.
  """
  @spec rename(Session.t(), String.t(), String.t(), non_neg_integer(), String.t()) ::
          :ok | {:error, term()}
  def rename(session, from, to, bytes, what) do
    case Session.sftp(session, :rename, [String.to_charlist(from), String.to_charlist(to)]) do
      :ok ->
        :ok

      {:error, reason} when reason in [:file_already_exists, :failure] ->
        with :ok <- still_whole(session, from, bytes, what, reason),
             :ok <- delete(session, to, what),
             do: rename_again(session, from, to, what)

      {:error, reason} ->
        {:error, Errors.op(:change, "moving #{what} into place", reason)}
    end
  end

  defp still_whole(session, from, bytes, what, reason) do
    case lstat(session, from, what) do
      {:ok, %File.Stat{type: :regular, size: ^bytes}} -> :ok
      {:error, _reason} = error -> error
      _gone_or_changed -> {:error, Errors.op(:change, "moving #{what} into place", reason)}
    end
  end

  defp rename_again(session, from, to, what) do
    case Session.sftp(session, :rename, [String.to_charlist(from), String.to_charlist(to)]) do
      :ok -> :ok
      {:error, reason} -> {:error, Errors.op(:change, "moving #{what} into place", reason)}
    end
  end

  @doc """
  `:ok` unless `subdir` is a symbolic link (refused): checked before a file
  in it is read, deleted or aborted. A missing subdirectory passes, and the
  file's own check answers for it.
  """
  @spec subdir_not_linked(Session.t(), Target.t(), String.t()) :: :ok | {:error, term()}
  def subdir_not_linked(session, target, subdir) do
    case lstat(session, Target.dir(target, subdir), subdir) do
      {:ok, %File.Stat{type: :symlink}} -> {:error, link(subdir)}
      {:error, _reason} = error -> error
      _dir_or_absent -> :ok
    end
  end

  @doc "The refusal of a symbolic link where a file or folder of Kiln's must be."
  @spec link(String.t()) :: {:permanent, String.t()}
  def link(what),
    do: {:permanent, "#{what} on the server is a symbolic link; Kiln doesn't follow links there"}
end
