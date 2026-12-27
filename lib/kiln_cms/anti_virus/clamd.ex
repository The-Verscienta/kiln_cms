defmodule KilnCMS.AntiVirus.Clamd do
  @moduledoc """
  Talks to ClamAV's `clamd` over TCP or a Unix socket (part of #2263).

  The file is **sent** (`INSTREAM`), never named: `clamd` needs no access to
  Kiln's disk. One connection per command, always closed.

      zINSTREAM\\0 <size::32><chunk> <size::32><chunk> … <0::32>   →   stream: OK\\0

  ## Only one answer is clean

  Exactly `stream: OK\\0`, and only once the whole file and the closing
  zero-length chunk are sent. An `OK` seen sooner is about a file `clamd` has
  not seen the end of, so it is an error. `… FOUND` and `… ERROR`
  count whenever they come: `clamd` answers and hangs up part-way through when
  a file is over its `StreamMaxLength`, so an answer is looked for before each
  chunk. Once a send has failed there is nothing left to read (`:gen_tcp` closes
  the socket with it), so an answer lost that way is `:connection_lost`.

  The closing chunk is sent only when as many bytes went out as the file held
  when it was opened, so an `OK` is never about part of a file. `clamd` answers
  `OK` to 5 bytes or fewer without scanning them, so those are refused here.

  ## One deadline

  Every step (connect, each send, each read) gets what is left of the scan's
  deadline, never a timeout of its own. A peer that reads or answers one byte
  at a time cannot hold a scan open past it. The exception is a name lookup,
  which OTP does not bound: `KilnCMS.AntiVirus` runs this module in a process it
  kills at the deadline.

  `clamd` has no password and no encryption, so anything that can reach the
  port can use it, and anything on the path can read the files. Use a private
  network or a socket.
  """
  @behaviour KilnCMS.AntiVirus

  @connect_timeout_ms 5_000
  @chunk_bytes 64 * 1024
  @max_reply_bytes 4 * 1024
  @max_text 200
  # `clamd` skips a stream this short and says OK (`cl_scandesc_callback`).
  @unscanned_bytes 5

  @clean "stream: OK"

  @impl KilnCMS.AntiVirus
  def scan(path, config, deadline) do
    with {:ok, file, size} <- open(path) do
      try do
        connected(config, deadline, &stream(&1, file, size, deadline))
      after
        :file.close(file)
      end
    end
  end

  @impl KilnCMS.AntiVirus
  def status(config, deadline) do
    with {:ok, "PONG"} <- command(config, "zPING\0", deadline),
         {:ok, reply} <- command(config, "zVERSION\0", deadline) do
      parse_version(reply)
    else
      {:ok, _not_pong} -> {:error, :unexpected_reply}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- scanning --------------------------------------------------------------

  # Regular files only: opening a FIFO or a device could block for ever, out of
  # the deadline's reach.
  defp open(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size > @unscanned_bytes <-
           File.stat(path),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      {:ok, file, size}
    else
      {:ok, %File.Stat{type: :regular}} -> {:error, :too_small}
      _unreadable -> {:error, :unreadable_file}
    end
  end

  defp stream(socket, file, size, deadline) do
    with :ok <- send_bytes(socket, "zINSTREAM\0", deadline),
         do: send_chunks(socket, file, size, deadline)
  end

  # `unsent` is how much of the file is still to come.
  defp send_chunks(socket, file, unsent, deadline) do
    with :silent <- poll(socket, deadline),
         {:ok, chunk} <- read_chunk(file, unsent),
         :ok <- send_bytes(socket, [<<byte_size(chunk)::32>>, chunk], deadline) do
      if chunk == "",
        do: verdict(read_reply(socket, "", deadline)),
        else: send_chunks(socket, file, unsent - byte_size(chunk), deadline)
    else
      {:replied, reply} -> early(verdict(reply))
      {:error, reason} -> {:error, reason}
    end
  end

  # The end of the file is an empty chunk, which is also how the protocol says
  # the stream is over. Only when all of it was sent, no more and no less.
  defp read_chunk(file, unsent) do
    case :file.read(file, @chunk_bytes) do
      {:ok, chunk} when byte_size(chunk) <= unsent -> {:ok, chunk}
      :eof when unsent == 0 -> {:ok, ""}
      _changed_or_unreadable -> {:error, :unreadable_file}
    end
  end

  # Has `clamd` answered while we were still sending?
  defp poll(socket, deadline) do
    case :gen_tcp.recv(socket, 0, 0) do
      {:error, :timeout} -> :silent
      {:ok, data} -> {:replied, continue_reply(socket, data, deadline)}
      {:error, _closed} -> {:replied, {:error, :connection_lost}}
    end
  end

  defp early(:clean), do: {:error, :unexpected_reply}
  defp early(other), do: other

  defp verdict({:error, reason}), do: {:error, reason}
  defp verdict({:ok, @clean}), do: :clean

  defp verdict({:ok, reply}) do
    cond do
      # Not malware: `clamd` giving up at a limit, with `AlertExceedsMax` on.
      String.match?(reply, ~r/\Astream: Heuristics\.Limits\.Exceeded\S* FOUND\z/) ->
        {:error, :limits_exceeded}

      match = Regex.run(~r/\Astream: (.+) FOUND\z/s, reply) ->
        {:infected, match |> Enum.at(1) |> printable()}

      not String.ends_with?(reply, "ERROR") ->
        {:error, :unexpected_reply}

      String.contains?(reply, "size limit exceeded") ->
        {:error, :size_limit}

      true ->
        {:error, :scanner_error}
    end
  end

  # --- health ----------------------------------------------------------------

  defp command(config, command, deadline) do
    connected(config, deadline, fn socket ->
      with :ok <- send_bytes(socket, command, deadline),
           do: read_reply(socket, "", deadline)
    end)
  end

  # "ClamAV 1.4.1/27500/Tue Dec 24 08:12:34 2026", or only "ClamAV 1.4.1" from
  # a daemon with no signature database.
  defp parse_version("ClamAV " <> _rest = reply) do
    case String.split(reply, "/", parts: 3) do
      [version, _database, date] ->
        {:ok, %{version: printable(version), signatures_at: parse_date(date)}}

      [version | _none] ->
        {:ok, %{version: printable(version), signatures_at: nil}}
    end
  end

  defp parse_version(_other), do: {:error, :unexpected_reply}

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # C's `ctime`, in the daemon's own time zone, which it does not name. Hours
  # do not matter to a check that counts days.
  defp parse_date(date) do
    with [_all, month, day, hour, minute, second, year] <-
           Regex.run(
             ~r/\A[A-Z][a-z]{2} ([A-Z][a-z]{2}) +(\d{1,2}) (\d{2}):(\d{2}):(\d{2}) (\d{4})\s*\z/,
             date
           ),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)),
         [day, hour, minute, second, year] =
           Enum.map([day, hour, minute, second, year], &String.to_integer/1),
         {:ok, at} <- NaiveDateTime.new(year, index + 1, day, hour, minute, second) do
      at
    else
      _unknown -> nil
    end
  end

  # --- the connection --------------------------------------------------------

  defp connected(config, deadline, fun) do
    case connect(config, min(deadline, now() + @connect_timeout_ms)) do
      {:ok, socket} ->
        try do
          fun.(socket)
        after
          :gen_tcp.close(socket)
        end

      {:error, _reason} ->
        {:error, if(now() >= deadline, do: :timeout, else: :unreachable)}
    end
  end

  # `linger: {true, 0}` drops what is still queued when the socket closes.
  # Without it, closing on a peer that stopped reading waits seconds or minutes
  # for the queue to drain, and so does the death of the process that owns it.
  @options [:binary, active: false, linger: {true, 0}]

  defp connect(config, deadline) do
    case config[:socket] do
      nil -> connect_tcp(String.to_charlist(config[:host]), config[:port] || 3310, deadline)
      path -> :gen_tcp.connect({:local, path}, 0, @options, left(deadline))
    end
  end

  # An address as given; a name over IPv4, then IPv6 when it has no IPv4
  # address (an AAAA-only private network, such as Fly's).
  defp connect_tcp(host, port, deadline) do
    case :inet.parse_address(host) do
      {:ok, address} ->
        :gen_tcp.connect(address, port, @options, left(deadline))

      {:error, _a_name} ->
        case :gen_tcp.connect(host, port, [:inet | @options], left(deadline)) do
          # Also what a lookup that got no answer comes back as, in its own time.
          {:error, :nxdomain} -> connect_ipv6(host, port, left(deadline))
          result -> result
        end
    end
  end

  defp connect_ipv6(_host, _port, 0), do: {:error, :timeout}
  defp connect_ipv6(host, port, ms), do: :gen_tcp.connect(host, port, [:inet6 | @options], ms)

  defp send_bytes(socket, data, deadline) do
    with ms when ms > 0 <- left(deadline),
         :ok <- :inet.setopts(socket, send_timeout: ms),
         :ok <- :gen_tcp.send(socket, data) do
      :ok
    else
      0 -> {:error, :timeout}
      {:error, :timeout} -> {:error, :timeout}
      {:error, _closed} -> {:error, :connection_lost}
    end
  end

  # One reply: everything up to the NUL that ends it, and nothing after. A
  # connection closed before the NUL is a cut reply, whatever it says so far.
  defp read_reply(socket, reply, deadline) do
    case :gen_tcp.recv(socket, 0, left(deadline)) do
      {:ok, data} -> continue_reply(socket, reply <> data, deadline)
      {:error, :timeout} -> {:error, :timeout}
      {:error, _closed} when reply == "" -> {:error, :connection_lost}
      {:error, _closed} -> {:error, :unexpected_reply}
    end
  end

  defp continue_reply(_socket, reply, _deadline) when byte_size(reply) > @max_reply_bytes,
    do: {:error, :unexpected_reply}

  defp continue_reply(socket, reply, deadline) do
    case :binary.split(reply, "\0") do
      [_unfinished] -> read_reply(socket, reply, deadline)
      [whole, ""] -> {:ok, whole}
      [_whole, _more] -> {:error, :unexpected_reply}
    end
  end

  defp left(deadline), do: max(deadline - now(), 0)
  defp now, do: System.monotonic_time(:millisecond)

  # What the daemon wrote, made safe for a log line and a page.
  defp printable(text) do
    text
    |> String.replace_invalid()
    |> String.replace(~r/[\p{C}\x{2028}\x{2029}]/u, "")
    |> String.slice(0, @max_text)
  end
end
