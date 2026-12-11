defmodule KilnCMS.Backups.Destination.Webdav.Upload do
  @moduledoc """
  How a WebDAV destination copies one file (#2222): under a temporary name,
  then moved into place, so a later listing never sees half a file.

    1. The subfolder is made where missing
       (`KilnCMS.Backups.Destination.Webdav.Files.ensure_dir/3`).
    2. A step's temporary files (`<name>.partial`, `<name>.<tag>.partial`)
       a stopped node left there are removed once older than
       `KilnCMS.Backups.Retention.partial_grace_s/0`; one whose age the
       server doesn't say is left alone.
    3. A file already in place with the same size and sha256 (read back
       whole only when the size matches) is not sent again:
       `{:ok, :already_present}`.
    4. The file is sent whole with one `PUT` to
       `KilnCMS.Backups.Artifact.partial_name/2` with the step's `:tag`,
       streamed from disk with its `content-length` (never chunked: many
       servers refuse a chunked `PUT`).
    5. The temporary file's size must be the file's; then the step's lease
       (`opts[:holds]`) is checked.
    6. It is moved into place (`MOVE`, `Overwrite: T`). A `MOVE` retried
       after an answer was lost, and answered `404`, is done when the file
       in place has the size sent.

  No resume (ADR 0069): a retry sends the whole file again. What lands is
  checked by size, not read back. A failure after the `PUT` began removes
  the temporary file, best-effort; a lost lease leaves it to the sweep.
  """

  alias KilnCMS.Backups.{Artifact, Retention}
  alias KilnCMS.Backups.Destination.Sftp.Upload, as: SftpUpload
  alias KilnCMS.Backups.Destination.Webdav.{Client, Errors, Files, Target}
  alias KilnCMS.Backups.Destination.Webdav.Errors.Error

  @chunk 1024 * 1024

  @doc """
  Copies `file` (`Kiln.BackupDestination.file`) to `target`. See the
  moduledoc. `opts`: `:tag`, `:holds`.
  """
  @spec put(Client.t(), Target.t(), map(), keyword()) ::
          :ok | {:ok, :already_present} | {:error, term()}
  def put(client, target, %{subdir: subdir, name: name} = file, opts) do
    with {:ok, _dir} <- Files.ensure_dir(client, target, subdir) do
      sweep(client, target, subdir)
      dest = Target.file_url(target, subdir, name)

      case present(client, target, dest, file) do
        :present -> {:ok, :already_present}
        :absent -> upload_whole(client, target, dest, file, opts)
        {:error, _reason} = error -> error
      end
    end
  end

  ## Already there

  defp present(client, target, dest, file) do
    what = "#{file.subdir}/#{file.name}"

    case Files.stat(client, dest, target.segments ++ [file.subdir, file.name], what) do
      {:ok, bytes} when bytes == file.bytes -> same_content(client, dest, file, what)
      {:ok, _other_size} -> :absent
      :absent -> :absent
      {:error, _reason} = error -> error
    end
  end

  defp same_content(client, dest, file, what) do
    with {:ok, digest} <- Files.hash(client, dest, file.bytes, what) do
      if digest == String.downcase(to_string(file.sha256)), do: :present, else: :absent
    end
  end

  ## Sending

  defp upload_whole(client, target, dest, file, opts) do
    partial_name = Artifact.partial_name(file.name, Keyword.get(opts, :tag))
    partial = Target.file_url(target, file.subdir, partial_name)
    segments = target.segments ++ [file.subdir, partial_name]
    holds = Keyword.get(opts, :holds, fn -> :ok end)

    with :ok <- send_whole(client, partial, file, partial_name),
         :ok <- whole(client, partial, segments, file, partial_name),
         :ok <- holds.() do
      move(client, target, partial, dest, file, partial_name)
    else
      {:error, :superseded} = superseded ->
        superseded

      {:error, _reason} = error ->
        Files.delete(client, partial, partial_name)
        error
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp send_whole(client, url, file, partial_name) do
    body = File.stream!(file.path, @chunk)

    case Client.call(client, :put, url,
           body: body,
           headers: [{"content-length", Integer.to_string(file.bytes)}]
         ) do
      {:ok, _response} -> :ok
      {:error, reason} -> {:error, Errors.step("writing #{partial_name}", reason)}
    end
  end

  defp whole(client, url, segments, file, partial_name) do
    case Files.stat(client, url, segments, partial_name) do
      {:ok, bytes} when bytes == file.bytes ->
        :ok

      {:ok, nil} ->
        {:error, "the server didn't say how large #{partial_name} is; nothing was kept"}

      {:ok, bytes} ->
        {:error,
         "#{file.name}: the server holds #{bytes} of #{file.bytes} bytes; nothing was kept"}

      :absent ->
        {:error, "#{partial_name} disappeared from the server"}

      {:error, _reason} = error ->
        error
    end
  end

  # `Destination` is the final URL with the host as typed, never the pinned
  # address: a server compares it with its own name.
  defp move(client, target, partial, dest, file, partial_name) do
    attempts = :counters.new(1, [])
    what = "moving #{file.subdir}/#{file.name} into place"

    moved =
      Client.retry(client, fn ->
        :counters.add(attempts, 1, 1)

        Client.request(client, :move, partial,
          headers: [{"destination", dest}, {"overwrite", "T"}]
        )
      end)

    case moved do
      {:ok, _response} ->
        :ok

      {:error, %Error{class: :not_found} = missing} ->
        if :counters.get(attempts, 1) > 1,
          do: moved_before?(client, target, dest, file, what, missing),
          else: {:error, Errors.step(what, missing)}

      # A MOVE that failed for a reason that may pass (a proxy's `502`, a
      # timeout) may still have happened: its temporary file is left. The
      # next run finds the file in place (`present/4`) or sends it again
      # under a new temporary name; a temporary file left over is swept
      # once older than the grace.
      {:error, %Error{class: :permanent} = reason} ->
        Files.delete(client, partial, partial_name)
        {:error, Errors.step(what, reason)}

      {:error, reason} ->
        {:error, Errors.step(what, reason)}
    end
  end

  # An earlier attempt's answer was lost: the file in place, of the size
  # sent, is that attempt's.
  defp moved_before?(client, target, dest, file, what, error) do
    segments = target.segments ++ [file.subdir, file.name]

    case Files.stat(client, dest, segments, "#{file.subdir}/#{file.name}") do
      {:ok, bytes} when bytes == file.bytes -> :ok
      {:error, _reason} = failed -> failed
      _absent_or_other -> {:error, Errors.step(what, error)}
    end
  end

  ## Stale temporary files

  # A step's temporary files a stopped node left, older than the grace.
  # One with no readable time is left alone. Best-effort.
  defp sweep(client, target, subdir) do
    cutoff = DateTime.add(DateTime.utc_now(), -Retention.partial_grace_s(), :second)

    with {:ok, entries} <- Files.entries(client, target, subdir) do
      for %{collection?: false, name: name, mtime: %DateTime{} = at} <- entries,
          SftpUpload.step_partial?(name),
          DateTime.compare(at, cutoff) == :lt do
        Files.delete(client, Target.file_url(target, subdir, name), name)
      end
    end

    :ok
  end
end
