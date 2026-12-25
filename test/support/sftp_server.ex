defmodule KilnCMS.Test.SftpServer do
  @moduledoc """
  A real SFTP server for the SFTP destination's tests (#2222): OTP's own
  `:ssh` daemon with `:ssh_sftpd`, on `127.0.0.1` and a free port, serving a
  temporary directory, with a host key of its own made per server.

  It behaves like OpenSSH's `sftp-server` where that matters: a write over
  256 KiB is refused (`sftp-server` ends the session), and reads answer at
  most 48 KiB, so a client that doesn't loop on short reads fails.

  Every authentication attempt is reported to the test process as
  `{:sftp_auth, method, user}`, and every write's size as
  `{:sftp_write, bytes}`, so a test can assert that no credential reached
  the server, or that no write was too large. Every listing is reported as
  `{:sftp_list, path}` and every stat that follows links as
  `{:sftp_stat, path}`, with the path as the server sees it (under its
  root), so a test can count what resolving a path cost.

  Start with `start!/1`; stop with `stop/1` (the `on_exit` is the caller's).
  """

  alias KilnCMS.Backups.Destination.Sftp.HostKey

  @user "kiln"
  @password "correct horse battery"

  defmodule KeyCb do
    @moduledoc false
    @behaviour :ssh_server_key_api

    @impl :ssh_server_key_api
    def host_key(algorithm, options) do
      key = options[:key_cb_private][:host_key]

      if :ssh_transport.valid_key_sha_alg(:private, key, algorithm),
        do: {:ok, key},
        else: {:error, :no_key}
    end

    @impl :ssh_server_key_api
    def is_auth_key(public_key, user, options) do
      private = options[:key_cb_private]
      send(private[:test], {:sftp_auth, :publickey, to_string(user)})
      public_key == private[:authorized]
    end
  end

  defmodule Files do
    @moduledoc false
    @behaviour :ssh_sftpd_file_api

    @max_message 256 * 1024
    @short_read 48 * 1024

    @impl true
    def close(io, test), do: {:ssh_sftpd_file.close(io, []) |> elem(0), test}
    @impl true
    def delete(path, test), do: {:ssh_sftpd_file.delete(path, []) |> elem(0), test}
    @impl true
    def del_dir(path, test), do: {:ssh_sftpd_file.del_dir(path, []) |> elem(0), test}
    @impl true
    def get_cwd(test), do: {:ssh_sftpd_file.get_cwd([]) |> elem(0), test}
    @impl true
    def is_dir(path, test), do: {:ssh_sftpd_file.is_dir(path, []) |> elem(0), test}
    # Every listing is reported, as `{:sftp_list, path}`.
    @impl true
    def list_dir(path, {test, _delay, _exact_root, unlistable} = state) do
      name = :unicode.characters_to_binary(path)
      send(test, {:sftp_list, name})

      case unlistable do
        %{^name => errno} -> {{:error, errno}, state}
        _listable -> listed(path, state)
      end
    end

    defp listed(path, {_test, _delay, nil, _unlistable} = state),
      do: {:ssh_sftpd_file.list_dir(path, []) |> elem(0), state}

    # Erlang on macOS answers a listing in NFC whatever is on disk; a
    # byte-exact server answers the names as they are.
    defp listed(path, state) do
      exact(path, state, fn ->
        names = path |> :unicode.characters_to_binary() |> KilnCMS.Test.SftpServer.raw_names()
        # As `:ssh_sftpd_file` answers: `{result, file_state}`.
        {{:ok, Enum.map(names, &:unicode.characters_to_list/1)}, []}
      end)
    end

    @impl true
    def make_dir(path, test),
      do: exact(:filename.dirname(path), test, fn -> :ssh_sftpd_file.make_dir(path, []) end)

    @impl true
    def make_symlink(a, b, test),
      do: {:ssh_sftpd_file.make_symlink(a, b, []) |> elem(0), test}

    @impl true
    def open(path, flags, test),
      do: exact(:filename.dirname(path), test, fn -> :ssh_sftpd_file.open(path, flags, []) end)

    @impl true
    def position(io, offset, test),
      do: {:ssh_sftpd_file.position(io, offset, []) |> elem(0), test}

    # As OpenSSH: a read answers at most so much, however much was asked.
    @impl true
    def read(io, length, test),
      do: {:ssh_sftpd_file.read(io, min(length, @short_read), []) |> elem(0), test}

    @impl true
    def read_link(path, test), do: {:ssh_sftpd_file.read_link(path, []) |> elem(0), test}

    @impl true
    def read_link_info(path, test),
      do: exact(path, test, fn -> :ssh_sftpd_file.read_link_info(path, []) end)

    # Every stat that follows links is reported, as `{:sftp_stat, path}`:
    # what resolving a base path costs (#3765).
    @impl true
    def read_file_info(path, {test, _delay, _exact_root, _unlistable} = state) do
      send(test, {:sftp_stat, :unicode.characters_to_binary(path)})
      exact(path, state, fn -> :ssh_sftpd_file.read_file_info(path, []) end)
    end

    @impl true
    def rename(from, to, test) do
      # As `ssh_sftpd`: an existing target is refused, so the client's
      # delete-then-rename path is the one exercised.
      if File.exists?(to),
        do: {{:error, :eexist}, test},
        else: {:ssh_sftpd_file.rename(from, to, []) |> elem(0), test}
    end

    # As OpenSSH: a message over 256 KiB ends nothing here, but is refused.
    @impl true
    # The state is `{test_pid, write_delay_ms, exact_root, unlistable}`.
    def write(io, data, {test, delay, _exact_root, _unlistable} = state) do
      bytes = IO.iodata_length(data)
      send(test, {:sftp_write, bytes})
      if delay > 0, do: Process.sleep(delay)

      if bytes > @max_message,
        do: {{:error, :einval}, state},
        else: {:ssh_sftpd_file.write(io, data, []) |> elem(0), state}
    end

    @impl true
    def write_file_info(path, info, test),
      do: {:ssh_sftpd_file.write_file_info(path, info, []) |> elem(0), test}

    # With `exact_names: true`, a path below the root is found only when
    # each of its names has the very bytes of an entry on disk, as on a
    # Linux file system; macOS's APFS would also find a folder by another
    # Unicode composition of its name. A path is written to disk in the
    # bytes the client sent, on either system.
    defp exact(_path, {_test, _delay, nil, _unlistable} = state, fun),
      do: {elem(fun.(), 0), state}

    defp exact(path, {_test, _delay, root, _unlistable} = state, fun) do
      if exact?(:unicode.characters_to_binary(path), root),
        do: {elem(fun.(), 0), state},
        else: {{:error, :enoent}, state}
    end

    defp exact?(path, root) do
      case String.split(path, root <> "/", parts: 2) do
        ["", rest] ->
          rest
          |> String.split("/", trim: true)
          |> Enum.reduce_while(root, &on_disk/2)
          |> is_binary()

        _outside_or_root ->
          true
      end
    end

    defp on_disk(name, dir) do
      if name in KilnCMS.Test.SftpServer.raw_names(dir),
        do: {:cont, Path.join(dir, name)},
        else: {:halt, false}
    end
  end

  @doc """
  The names in `dir` as the bytes on disk (`[]` when it can't be listed).
  Erlang's own listing can't show them on macOS, where it answers every
  name in composed Unicode form (NFC).
  """
  def raw_names(dir) do
    # In a process of its own, unlinked: the server's channel process traps
    # exits, and the `ls` port's exit would end its session.
    {pid, ref} =
      spawn_monitor(fn ->
        names =
          case System.cmd("ls", ["-1A", dir], stderr_to_stdout: true) do
            {out, 0} -> String.split(out, "\n", trim: true)
            {_error, _status} -> []
          end

        exit({:names, names})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:names, names}} -> names
    end
  end

  @doc "The username the server accepts."
  def user, do: @user

  @doc "The password the server accepts."
  def password, do: @password

  @doc """
  Starts a server for the calling test. Options: `:host_key` (a private key;
  a fresh Ed25519 one by default), `:root` (a fresh temporary directory by
  default), `:write_delay_ms` (a pause in every write, to hold an upload
  mid-file), `:drop_on_login` (the server's side of the connection dies when
  a password is checked, after the host key was), `:exact_names` (names are
  matched byte for byte, as on Linux, not by Unicode composition, as on
  macOS), `:unlistable` (a map of folders, as the client names them, to the
  error their listing answers, `:eacces` for permission denied, while what
  is in them still answers by name), `:port` (a free one by default; another server's, once stopped, to
  stand in for it under another key), `:kex` (the key exchanges the server
  offers; OTP's defaults otherwise). Returns a map: `daemon`, `port`, `root`, `host_key`, `type`,
  `fingerprint`, and `client_key`, the PEM of a key the server authorizes.
  """
  def start!(opts \\ []) do
    Application.ensure_all_started(:ssh)

    test = self()
    host_key = Keyword.get_lazy(opts, :host_key, fn -> ed25519() end)
    client = ed25519()
    root = Keyword.get_lazy(opts, :root, &tmp_dir/0)
    system_dir = tmp_dir()

    drop? = Keyword.get(opts, :drop_on_login, false)

    pwdfun = fn user, password ->
      send(test, {:sftp_auth, :password, to_string(user)})
      # The connection dropped mid-login, after the key exchange.
      if drop?, do: Process.exit(self(), :kill)
      to_string(user) == @user and to_string(password) == @password
    end

    {:ok, daemon} =
      :ssh.daemon({127, 0, 0, 1}, Keyword.get(opts, :port, 0),
        system_dir: String.to_charlist(system_dir),
        key_cb: {KeyCb, host_key: host_key, authorized: public(client), test: test},
        pwdfun: pwdfun,
        auth_methods: ~c"publickey,password",
        modify_algorithms: [],
        preferred_algorithms: preferred_algorithms(opts),
        subsystems: [
          :ssh_sftpd.subsystem_spec(
            root: String.to_charlist(root),
            cwd: ~c"/",
            file_handler:
              {Files,
               {test, Keyword.get(opts, :write_delay_ms, 0),
                if(Keyword.get(opts, :exact_names, false), do: physical(root)),
                Map.new(Keyword.get(opts, :unlistable, %{}), fn {dir, errno} ->
                  {physical(root) <> dir, errno}
                end)}}
          )
        ]
      )

    {:ok, info} = :ssh.daemon_info(daemon)

    %{
      daemon: daemon,
      port: Keyword.fetch!(info, :port),
      root: root,
      host_key: host_key,
      type: HostKey.type(public(host_key)),
      fingerprint: HostKey.fingerprint(public(host_key)),
      client_key: pem(client)
    }
  end

  defp preferred_algorithms(opts) do
    case Keyword.get(opts, :kex) do
      nil -> :ssh.default_algorithms()
      kex -> Keyword.put(:ssh.default_algorithms(), :kex, kex)
    end
  end

  @doc "Stops the server and removes its directory."
  def stop(%{daemon: daemon, root: root}) do
    :ssh.stop_daemon(daemon)
    File.rm_rf(root)
    :ok
  end

  @doc "A fresh Ed25519 private key."
  def ed25519, do: :public_key.generate_key({:namedCurve, :ed25519})

  @doc "The public half of an EC (Ed25519 included) private key."
  def public(key) when elem(key, 0) == :ECPrivateKey,
    do: {{:ECPoint, elem(key, 4)}, elem(key, 3)}

  @doc "A private key as an unencrypted PKCS#8 PEM."
  def pem(key), do: :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])

  # The root as the server names it in a call, with no link in it (macOS's
  # `/var` is `/private/var`).
  defp physical(dir) do
    {path, 0} = System.cmd("pwd", ["-P"], cd: dir)
    String.trim_trailing(path, "\n")
  end

  defp tmp_dir do
    dir = Path.join(System.tmp_dir!(), "kiln-sftp-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    dir
  end
end
