defmodule KilnCMS.Backups.Destination.Sftp do
  @moduledoc """
  A backup destination on an SFTP server (#2222): a NAS, a storage box, any
  host with OpenSSH. Kiln's own, beside Local, Rclone and S3, built on OTP's
  `:ssh` and `:ssh_sftp`. No plain FTP: it sends credentials in the clear.

  Settings: `host`, `port` (22 when blank), `username`, `path` (absolute);
  secrets: `password` and/or `private_key` (both stored encrypted and never
  shown again). A file is kept as `<path>/<subdir>/<name>`. Where it may
  connect is `KilnCMS.Backups.Destination.Sftp.Target`'s to decide
  (`BACKUP_SFTP_PRIVATE_HOSTS` opens private hosts, ADR 0069); which
  credentials are usable, `KilnCMS.Backups.Destination.Sftp.Credentials`'.

  ## The host key (ADR 0079)

  A destination is trusted to one host key, which a platform admin confirms
  on the Destinations tab (the `trust_backup_destination_host_key` code interface)
  and which is stored on the row, never in its editable settings. Until
  then every call refuses, and the destination can't be enabled. Every
  connection offers only the trusted key's algorithm and checks the key
  before logging in (`KilnCMS.Backups.Destination.Sftp.HostKey`). A key that
  changed fails the destination permanently and raises an instance security
  event and a platform security alert
  (`KilnCMS.Backups.Destination.Sftp.HostKeyAlert`).

  The core passes the trusted key in the config's settings, under
  `"__host_key_algorithm"` and `"__host_key_fingerprint"`
  (`KilnCMS.Backups.DestinationConfig.to_config/1`); no form can set them.

  ## Calls

  Every call parses the settings, pins the host and connects again
  (`KilnCMS.Backups.Destination.Sftp.Session`), and closes the connection
  before it returns, also when it is killed. Uploads resume
  (`KilnCMS.Backups.Destination.Sftp.Upload`); file operations refuse
  symbolic links where Kiln's own files and folders must be
  (`KilnCMS.Backups.Destination.Sftp.Files`).

  A path with non-ASCII folder names is looked up on the server on every
  call (#3426). A retention pass looks it up once: its listing (`list/2`)
  remembers the spelling for its deletes (`delete/3`). Both are the core's
  own functions, beside the behaviour's `list/1` and `delete/2`.

  `test/1`, behind the form's Test button: connect (which checks the host
  key and the login), create the path where missing, then write, read back
  and delete a probe under `<path>/.kiln-test/`, whatever happened.
  """

  use Kiln.BackupDestination

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups.Destination.{Pass, RemotePath}

  alias KilnCMS.Backups.Destination.Sftp.{
    Credentials,
    Errors,
    Files,
    HostKey,
    HostKeyAlert,
    Session,
    Target,
    Upload
  }

  @test_dir ".kiln-test"

  @doc "The settings key the trusted host key's type travels under."
  @spec algorithm_key() :: String.t()
  def algorithm_key, do: "__host_key_algorithm"

  @doc "The settings key the trusted host key's fingerprint travels under."
  @spec fingerprint_key() :: String.t()
  def fingerprint_key, do: "__host_key_fingerprint"

  @impl Kiln.BackupDestination
  def kind, do: "sftp"

  @impl Kiln.BackupDestination
  def label, do: "SFTP server"

  @impl Kiln.BackupDestination
  def fields do
    [
      %{
        name: "host",
        type: :string,
        required?: true,
        help: "The server's host name or IP address, e.g. nas.example.com."
      },
      %{name: "port", type: :integer, required?: false, help: "22 when left blank."},
      %{name: "username", type: :string, required?: true, help: nil},
      %{
        name: "path",
        type: :string,
        required?: true,
        help:
          "An absolute folder on the server to keep backups in, e.g. /backups/kiln or " <>
            "/volume1/Backup Share/kiln."
      },
      %{name: "password", type: :secret, required?: false, help: nil},
      %{
        name: "private_key",
        type: :secret,
        required?: false,
        help:
          "An OpenSSH or PEM private key without a passphrase (Ed25519, ECDSA or RSA of " <>
            "2048 bits or more). A password, a key, or both."
      }
    ]
  end

  @impl Kiln.BackupDestination
  def supports, do: [:list, :delete, :resume]

  @impl Kiln.BackupDestination
  def validate(%Config{settings: settings, secrets: secrets}) do
    with {:ok, _target} <- Target.parse(settings), do: Credentials.validate(secrets)
  end

  @impl Kiln.BackupDestination
  def test(config) do
    session(config, [], fn session, target ->
      with {:ok, dir} <- Files.ensure_dir(session, target, @test_dir) do
        probe(session, dir)
      end
    end)
  end

  @impl Kiln.BackupDestination
  def put(config, %{subdir: subdir, name: name} = file, opts) do
    with :ok <- RemotePath.safe_ref(subdir, name) do
      session(config, opts, fn session, target -> Upload.put(session, target, file, opts) end)
    end
  end

  @impl Kiln.BackupDestination
  def abort_upload(config, %{subdir: subdir, name: name, checkpoint: checkpoint}, opts) do
    token = (checkpoint || %{})["token"]

    # A token is all that is read from the checkpoint, and only one of 16
    # hex digits: the path is the settings' own.
    with true <- Upload.token?(token),
         :ok <- RemotePath.safe_ref(subdir, name) do
      session(config, opts, fn session, target ->
        Upload.abort(session, target, subdir, name, token)
      end)
    else
      false -> :ok
      {:error, _reason} = error -> error
    end
  end

  @impl Kiln.BackupDestination
  def list(config) do
    session(config, [], &list_all/2)
  end

  defp list_all(session, target) do
    Enum.reduce_while(RemotePath.subdirs(), {:ok, []}, fn subdir, {:ok, acc} ->
      case Files.list(session, target, subdir) do
        {:ok, entries} -> {:cont, {:ok, acc ++ entries}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @doc """
  `list/1` for a retention pass (#3765), the core's own: a plugin's adapter
  has no such function. The base path is resolved as every call resolves it
  (`Files.resolve_base/2`), and the spelling found is remembered in
  `opts[:pass]` (`KilnCMS.Backups.Destination.Pass`) for the pass's deletes.
  The listing itself never uses a remembered spelling, so a folder renamed
  since an earlier pass is found, and "nothing there" is never the answer of
  a path that was only remembered.
  """
  @spec list(Config.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list(config, opts) when is_list(opts) do
    session(config, opts, &list_all/2, {:remember, Keyword.get(opts, :pass)})
  end

  @doc """
  `delete/2` for a retention pass (#3765), the core's own. With a base path
  that has non-ASCII folder names, `delete/2` asks the server how it spells
  each folder before every file; this uses the spelling `opts[:pass]`
  remembers from the pass's listing, and asks nothing.

  A remembered spelling is used only when it is the stored path in another
  Unicode form (`Files.spelling_of?/2`). When a delete under it fails, for
  whatever reason, the base is looked at once: still there, the failure
  stands as it would without a pass; gone (renamed, mid-pass), the base is
  resolved again, remembered, and the delete made once more under the
  spelling found. A file that answers "not there" under a remembered
  spelling is believed only once the base, resolved again, is still spelled
  that way: were the folder renamed and another put in its place mid-pass,
  the file would be looked for, and deleted, where the path now leads. So a
  file is never counted as deleted because its folder moved
  (`Files.delete_in/4`), and nothing is deleted anywhere the stored path
  doesn't name.

  Options: `:pass`; `:deadline`, as for `put/3`.
  """
  @spec delete(Config.t(), %{subdir: String.t(), name: String.t()}, keyword()) ::
          :ok | {:error, term()}
  def delete(config, %{subdir: subdir, name: name}, opts) when is_list(opts) do
    with :ok <- RemotePath.safe_ref(subdir, name),
         {:ok, _deleted_or_gone} <-
           session(
             config,
             opts,
             &Files.delete_in_told(&1, &2, subdir, name),
             {:recall, Keyword.get(opts, :pass)}
           ),
         do: :ok
  end

  @impl Kiln.BackupDestination
  def get(config, %{subdir: subdir, name: name}, to) do
    with :ok <- RemotePath.safe_ref(subdir, name) do
      session(config, [], &download(&1, &2, subdir, name, to))
    end
  end

  @impl Kiln.BackupDestination
  def delete(config, %{subdir: subdir, name: name}) do
    with :ok <- RemotePath.safe_ref(subdir, name) do
      session(config, [], &delete_file(&1, &2, subdir, name))
    end
  end

  defp download(session, target, subdir, name, to) do
    path = Target.file(target, subdir, name)

    with :ok <- Files.subdir_not_linked(session, target, subdir),
         {:ok, _digest} <- Files.download(session, path, to, "#{subdir}/#{name}"),
         do: :ok
  end

  # A linked subdirectory is refused before the file in it is looked at, and
  # a file already gone counts only while its folder is still there.
  defp delete_file(session, target, subdir, name),
    do: Files.delete_in(session, target, subdir, name)

  @impl Kiln.BackupDestination
  def describe(%Config{settings: settings}), do: Target.describe(settings)

  @doc """
  Where `config` writes, normalized for
  `KilnCMS.Backups.Destination.overlap?/2`: `{:sftp, host, port, username,
  segments}` (`Target.location/1`). The host key is no part of it.
  """
  @spec place(Config.t()) :: {:sftp, String.t(), non_neg_integer(), String.t(), [String.t()]}
  def place(%Config{settings: settings}), do: Target.location(settings)

  @doc """
  The host key a stored row (any map with a `:host_key`) trusts, as
  `{type, fingerprint}` from `host_key["algorithm"]` and `["fingerprint"]`,
  or `nil` when it trusts none. Retention compares two rows' keys
  (`KilnCMS.Backups.Retention.prune_blocker/3`, #3200); it is kept out of
  `place/1`, which keys what was sent where.
  """
  @spec trusted_key(map()) :: {String.t(), String.t()} | nil
  def trusted_key(%{host_key: %{"algorithm" => type, "fingerprint" => fingerprint}})
      when is_binary(type) and type != "" and is_binary(fingerprint) and fingerprint != "",
      do: {type, fingerprint}

  def trusted_key(_row), do: nil

  @doc """
  The host key `config` offers for `type` (or the one it prefers, with
  `nil`), read without logging in: `{:ok, {type, fingerprint}}`. The server
  is sent no credential. Behind the Destinations tab's "Check host key"
  (`KilnCMS.Backups.scan_destination_host_key/2`).

  Options: `:timeout` per connection (10 s).
  """
  @spec scan(Config.t(), String.t() | nil, keyword()) ::
          {:ok, {String.t(), String.t()}} | {:error, term()}
  def scan(%Config{settings: settings}, type, opts \\ []) do
    with {:ok, target} <- permanent(Target.parse(settings)) do
      Session.scan(target, type, opts)
    end
  end

  @doc """
  The host key of `config`'s server whose fingerprint is `expected` (as
  `ssh-keygen -lf` prints it): each type Kiln trusts is asked for in turn,
  one connection each, stopping at the first that matches.
  `{:ok, {type, fingerprint}}`, `{:error, :no_match}` when the server
  offers none with that fingerprint, or `{:error, reason}` when it can't be
  reached at all. No credential is sent.
  """
  @spec match(Config.t(), String.t(), keyword()) ::
          {:ok, {String.t(), String.t()}} | {:error, term()}
  def match(%Config{} = config, expected, opts \\ []) do
    with {:ok, _target} <- permanent(Target.parse(config.settings)) do
      case HostKey.normalize_fingerprint(expected) do
        {:ok, expected} ->
          config
          |> match_types(expected, HostKey.types(), opts, :no_match)
          |> explain_no_match(config, opts)

        :error ->
          {:error, {:permanent, "that is not a SHA256 fingerprint"}}
      end
    end
  end

  # Under KILN_CRYPTO_PROFILE=pq_required a server without the hybrid key
  # exchange fails every per-type scan the same way a type it doesn't offer
  # does. One scan for whatever it prefers then tells the two apart, and its
  # refusal says so (`KilnCMS.Crypto.TLS.refusal_hint/2`).
  defp explain_no_match({:error, :no_match} = result, config, opts) do
    if KilnCMS.Crypto.TLS.strict?(:backups) do
      case scan(config, nil, opts) do
        {:error, {:permanent, _message}} = refused -> refused
        _offered_or_unreachable -> result
      end
    else
      result
    end
  end

  defp explain_no_match(result, _config, _opts), do: result

  defp match_types(_config, _expected, [], _opts, last), do: {:error, last}

  defp match_types(config, expected, [type | rest], opts, last) do
    case scan(config, type, opts) do
      {:ok, {^type, fingerprint} = found} ->
        if HostKey.same?(fingerprint, expected),
          do: {:ok, found},
          else: match_types(config, expected, rest, opts, last)

      # A type the server doesn't offer.
      {:error, {:not_offered, ^type}} ->
        match_types(config, expected, rest, opts, last)

      # Unreachable or refused: no other type will fare better.
      {:error, _reason} = error ->
        error
    end
  end

  ## Calls

  defp session(%Config{settings: settings, secrets: secrets} = config, opts, fun, base \\ :fresh) do
    with {:ok, target} <- permanent(Target.parse(settings)),
         {:ok, trusted} <- trusted(settings),
         {:ok, credentials} <- permanent(Credentials.from_secrets(target.username, secrets)) do
      opened =
        Session.with_session(
          target,
          credentials,
          trusted,
          Keyword.take(opts, [:deadline]),
          &on_base(&1, target, fun, base)
        )

      case opened do
        {:error, {:host_key_mismatch, _type, offered}} ->
          {_type, trusted_fingerprint} = trusted
          HostKeyAlert.refused(config.id, trusted_fingerprint)
          HostKeyAlert.mismatch(config.id, kind(), offered, trusted_fingerprint)
          {:error, Errors.mismatch(offered, trusted_fingerprint)}

        other ->
          other
      end
    end
  end

  # The base as the server spells it (#3426): asked on every call, or, in a
  # retention pass, asked by its listing and remembered for its deletes
  # (#3765). An all-ASCII base has one spelling and is never asked about.
  defp on_base(session, target, fun, :fresh) do
    with {:ok, target} <- Files.resolve_base(session, target), do: fun.(session, target)
  end

  defp on_base(session, target, fun, {:remember, pass}) do
    with {:ok, resolved} <- Files.resolve_base(session, target) do
      Pass.put(pass, base_key(target), resolved.segments)
      fun.(session, resolved)
    end
  end

  defp on_base(session, target, fun, {:recall, pass}) do
    case recall(pass, target) do
      {:ok, known} ->
        case fun.(session, known) do
          {:error, _reason} = failed -> unless_moved(session, target, known, pass, fun, failed)
          {:ok, :gone} = gone -> if_still_there(session, target, known, pass, fun, gone)
          other -> other
        end

      :none ->
        on_base(session, target, fun, {:remember, pass})
    end
  end

  # Only the stored path in another Unicode form is ever recalled: what a
  # pass holds can't point a delete anywhere else.
  defp recall(pass, target) do
    with false <- Files.ascii_base?(target),
         {:ok, segments} <- Pass.get(pass, base_key(target)),
         true <- Files.spelling_of?(segments, target) do
      {:ok, %{target | segments: segments}}
    else
      _ascii_none_or_not_this_path -> :none
    end
  end

  # A call under a remembered spelling failed. One stat says whether the
  # base moved: when it is still there (or the server can't say), the
  # failure is the call's own. When it is gone, the spelling is asked for
  # again, once, and the call made again where the base now is.
  defp unless_moved(session, target, known, pass, fun, failed) do
    if Files.base_present?(session, known) == false do
      Pass.forget(pass, base_key(target))
      again_where_it_is(session, target, known, pass, fun, failed)
    else
      failed
    end
  end

  # The base asked for again: the call is made there when the spelling
  # differs, and `same` is the answer when it does not.
  defp again_where_it_is(session, target, known, pass, fun, same) do
    with {:ok, resolved} <- Files.resolve_base(session, target) do
      Pass.put(pass, base_key(target), resolved.segments)
      if resolved.segments == known.segments, do: same, else: fun.(session, resolved)
    end
  end

  # "Not there" under a remembered spelling proves nothing if the base was
  # renamed and another folder now answers to the old spelling. Asked again,
  # the same spelling confirms it; another one is where the file is looked
  # for instead.
  defp if_still_there(session, target, known, pass, fun, gone),
    do: again_where_it_is(session, target, known, pass, fun, gone)

  defp base_key(%Target{} = target),
    do: {:sftp_base, target.host, target.port, target.username, target.segments}

  defp trusted(settings) do
    case {settings[algorithm_key()], settings[fingerprint_key()]} do
      {type, fingerprint} when is_binary(type) and is_binary(fingerprint) ->
        {:ok, {type, fingerprint}}

      _none ->
        {:error,
         {:permanent,
          "confirm the server's host key first: a platform admin checks it on the " <>
            "Destinations tab (Check host key)"}}
    end
  end

  defp permanent({:error, message}) when is_binary(message), do: {:error, {:permanent, message}}
  defp permanent(other), do: other

  defp probe(session, dir) do
    hex = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    path = "#{dir}/kiln-test-#{hex}.txt"
    body = "Kiln backup destination test #{hex}\n"

    try do
      with {:ok, handle} <- Files.open(session, path, [:write, :binary], "a test file"),
           :ok <- write_probe(session, handle, body),
           {:ok, handle} <- Files.open(session, path, [:read, :binary], "the test file") do
        read = Files.read_range(session, handle, 0, byte_size(body), "the test file")
        Session.sftp(session, :close, [handle])

        case read do
          {:ok, ^body} -> :ok
          {:ok, _other} -> {:error, "the test file read back differs from what was written"}
          {:error, _reason} = error -> error
        end
      end
    after
      Files.remove(session, path, "the test file")
    end
  end

  defp write_probe(session, handle, body) do
    result = Session.sftp(session, :pwrite, [handle, 0, body])
    closed = Session.sftp(session, :close, [handle])

    case {result, closed} do
      {:ok, :ok} -> :ok
      {{:error, reason}, _closed} -> {:error, Errors.op(:write, "writing a test file", reason)}
      {:ok, {:error, reason}} -> {:error, Errors.op(:write, "writing a test file", reason)}
    end
  end
end
