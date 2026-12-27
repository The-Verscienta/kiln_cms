defmodule KilnCMS.Backups.Destination.Webdav do
  @moduledoc """
  A backup destination on a WebDAV server (#2222): Nextcloud, ownCloud, a
  NAS's WebDAV service, Apache's `mod_dav`, nginx with `dav-ext`. Kiln's
  own, beside Local, Rclone, S3 and SFTP, over `Req`.

  Settings: `url` (the folder's `https://` URL) and `username`; secret:
  `password` (stored encrypted and never shown again; an app password where
  the server has two-factor sign-in). A file is kept as
  `<url>/<subdir>/<name>`. Where it may connect is
  `KilnCMS.Backups.Destination.Webdav.Target`'s to decide (`https://` only,
  `BACKUP_WEBDAV_PRIVATE_HOSTS` opens private hosts, ADR 0069); how a
  request is sent, classified and retried,
  `KilnCMS.Backups.Destination.Webdav.Client`'s; how a file is copied,
  `KilnCMS.Backups.Destination.Webdav.Upload`'s. Every call parses the
  settings and pins the host again.

  Uploads don't resume: a file is sent whole under a temporary name, then
  moved into place, and a retry sends it whole again.

  The off-site step passes `:holds`, an option of the core's own that a
  plugin's adapter is never given: its lease check, made just before the
  file is moved into place.

  `test/1`, behind the form's Test button: find or make the folder, then
  write, read back and delete a probe under `<url>/.kiln-test/`, whatever
  happened.
  """

  use Kiln.BackupDestination

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups.Destination.RemotePath
  alias KilnCMS.Backups.Destination.Webdav.{Client, Errors, Files, Target, Upload}

  @test_dir ".kiln-test"

  @impl Kiln.BackupDestination
  def kind, do: "webdav"

  @impl Kiln.BackupDestination
  def label, do: "WebDAV server"

  @impl Kiln.BackupDestination
  def fields do
    [
      %{
        name: "url",
        type: :string,
        required?: true,
        help:
          "The folder's https:// URL, e.g. " <>
            "https://cloud.example.com/remote.php/dav/files/alice/Backups or " <>
            "https://nas.example.com/backups/kiln."
      },
      %{name: "username", type: :string, required?: true, help: nil},
      %{
        name: "password",
        type: :secret,
        required?: true,
        help: "With two-factor sign-in on, an app password."
      }
    ]
  end

  @impl Kiln.BackupDestination
  def supports, do: [:list, :delete]

  @impl Kiln.BackupDestination
  def validate(%Config{settings: settings, secrets: secrets}) do
    with {:ok, _target} <- Target.parse(settings), do: password(secrets)
  end

  @impl Kiln.BackupDestination
  def test(config) do
    with_client(config, [], fn client, target ->
      with {:ok, dir} <- step("finding the folder", Files.ensure_dir(client, target, @test_dir)) do
        probe(client, dir)
      end
    end)
  end

  @impl Kiln.BackupDestination
  def put(config, %{subdir: subdir, name: name} = file, opts) do
    with :ok <- RemotePath.safe_ref(subdir, name) do
      with_client(config, opts, &Upload.put(&1, &2, file, opts))
    end
  end

  @impl Kiln.BackupDestination
  def list(config) do
    with_client(config, [], fn client, target ->
      Enum.reduce_while(RemotePath.subdirs(), {:ok, []}, &list_subdir(client, target, &1, &2))
    end)
  end

  defp list_subdir(client, target, subdir, {:ok, acc}) do
    case Files.list(client, target, subdir) do
      {:ok, entries} -> {:cont, {:ok, acc ++ entries}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  @impl Kiln.BackupDestination
  def get(config, %{subdir: subdir, name: name}, to) do
    with :ok <- RemotePath.safe_ref(subdir, name) do
      with_client(config, [], &download(&1, &2, subdir, name, to))
    end
  end

  @impl Kiln.BackupDestination
  def delete(config, %{subdir: subdir, name: name}) do
    with :ok <- RemotePath.safe_ref(subdir, name) do
      with_client(config, [], &delete_file(&1, &2, subdir, name))
    end
  end

  @impl Kiln.BackupDestination
  def describe(%Config{settings: settings}), do: Target.describe(settings)

  @doc """
  Where `config` writes, normalized for
  `KilnCMS.Backups.Destination.overlap?/2`: `{:webdav, host, port,
  username, segments}` (`Target.location/1`).
  """
  @spec place(Config.t()) :: Target.location()
  def place(%Config{settings: settings}), do: Target.location(settings)

  defp download(client, target, subdir, name, to) do
    what = "#{subdir}/#{name}"
    url = Target.file_url(target, subdir, name)

    case Files.stat(client, url, target.segments ++ [subdir, name], what) do
      {:ok, size} when is_integer(size) ->
        with {:ok, _digest} <- Files.download(client, url, size, to, what), do: :ok

      {:ok, nil} ->
        {:error, "the server didn't say how large #{what} is"}

      :absent ->
        {:error, "#{what} is not on the server"}

      {:error, _reason} = error ->
        error
    end
  end

  # A folder of a backup file's name is never deleted: a WebDAV `DELETE`
  # of a folder takes everything in it.
  defp delete_file(client, target, subdir, name) do
    what = "#{subdir}/#{name}"
    url = Target.file_url(target, subdir, name)

    gone =
      case Files.stat(client, url, target.segments ++ [subdir, name], what) do
        {:ok, _size} -> Files.delete_or_gone(client, url, what)
        :absent -> :gone
        {:error, _reason} = error -> error
      end

    # A file already gone counts only while its folder is still there.
    with :gone <- gone, do: Files.subdir_present(client, target, subdir, what)
  end

  ## Calls

  defp with_client(%Config{settings: settings, secrets: secrets}, opts, fun) do
    with {:ok, target} <- permanent(Target.parse(settings)),
         :ok <- permanent(password(secrets)),
         {:ok, client} <-
           Client.new(target, target.username, secrets["password"],
             deadline: Keyword.get(opts, :deadline)
           ),
         {:ok, target} <- step("finding the folder", Files.resolve_base(client, target)) do
      client |> fun.(target) |> reason()
    end
  end

  defp password(secrets) do
    case secrets["password"] do
      password when is_binary(password) and password != "" -> :ok
      _missing -> {:error, "the password is missing"}
    end
  end

  defp permanent({:error, message}) when is_binary(message), do: {:error, {:permanent, message}}
  defp permanent(other), do: other

  defp reason({:error, reason}), do: {:error, Errors.to_reason(reason)}
  defp reason(other), do: other

  defp step(_what, {:ok, _value} = ok), do: ok
  defp step(_what, {:error, {:permanent, _message}} = error), do: error
  defp step(what, {:error, reason}), do: {:error, Errors.step(what, reason)}

  ## Test

  defp probe(client, dir) do
    hex = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    url = dir <> "kiln-test-#{hex}.txt"
    body = "Kiln backup destination test #{hex}\n"

    try do
      with {:ok, _put} <-
             step(
               "writing a test file",
               Client.call(client, :put, url,
                 body: body,
                 headers: [{"content-length", Integer.to_string(byte_size(body))}]
               )
             ),
           {:ok, %{body: read}} <-
             step("reading the test file back", Client.call(client, :get, url)) do
        if read == body,
          do: :ok,
          else: {:error, "the test file read back differs from what was written"}
      end
    after
      Client.call(client, :delete, url)
    end
  end
end
