defmodule KilnCMS.Readback.Page do
  @moduledoc """
  Asks a consumer's page what it shows (#3951): one anonymous `GET` through
  `KilnCMS.SafeFetch`, read down to its status and its revision markers.

  The request is the one an ordinary reader's browser would make, without
  asking any cache to step aside. It carries no cookie, credential, signature
  or query string, follows no redirect and reads at most 256 KB.

  ## The whole of it is bounded

  `SafeFetch`'s timeouts are per phase, and its receive timeout per chunk, so a
  server that drips a byte at a time is bounded by none of them. The request
  and the parsing run in a task that is killed at `timeout_ms/0`; a killed
  request gives its outbound slot back by itself.

  ## What comes back is a closed list

  `SafeFetch` describes a failure in text that can hold an address or a
  transport's own words. `reason/1` turns it into one of
  `KilnCMS.CMS.ReadbackObservation.reasons/0` and the text goes no further: not
  onto the record, nor into the log.

  A request this node could not send, for want of an outbound slot or a
  socket, is `:busy`: it says nothing about the page.
  """

  alias KilnCMS.Readback.Judge
  alias KilnCMS.Readback.Marker
  alias KilnCMS.SafeFetch

  @default_timeout_ms 30_000
  @max_bytes 256 * 1024
  @user_agent "KilnCMS-ReadBack"

  @doc "The most one look may take, everything included."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: Keyword.get(config(), :timeout_ms, @default_timeout_ms)

  @doc "Fetch `url`: what `KilnCMS.Readback.Judge` judges, or `:busy`."
  @spec look(String.t()) :: Judge.answer() | :busy
  def look(url) do
    node_state = :atomics.new(2, signed: false)

    case start(fn -> fetch(url, node_state) end) do
      {:ok, task} ->
        ended = Task.yield(task, timeout_ms()) || Task.shutdown(task, :brutal_kill)
        if starved?(node_state), do: :busy, else: answer(ended)

      :busy ->
        :busy
    end
  end

  defp answer({:ok, answer}), do: answer
  defp answer(nil), do: {:error, :timeout}
  # The task crashed, so no usable answer came back.
  defp answer({:exit, _reason}), do: {:error, :connection}

  # Raises when the supervisor is full and exits when it is not running.
  defp start(fun) do
    {:ok, Task.Supervisor.async_nolink(KilnCMS.TaskSupervisor, fun)}
  rescue
    _no_room -> :busy
  catch
    :exit, _not_running -> :busy
  end

  defp fetch(url, node_state) do
    options = [
      max_bytes: @max_bytes,
      truncate_body: true,
      max_redirects: 0,
      headers: [
        {"user-agent", @user_agent},
        {"accept", "text/html,application/xhtml+xml"},
        # The marker is read off the bytes as they arrive.
        {"accept-encoding", "identity"}
      ],
      pool: [on_event: &note(&1, node_state)],
      req_options: Keyword.get(config(), :req_options, [])
    ]

    case SafeFetch.get(url, options) do
      {:ok, %{status: 200, body: body}} -> {:page, 200, Marker.extract(body)}
      {:ok, %{status: status}} -> {:page, status, []}
      {:error, text} -> {:error, reason(text)}
    end
  rescue
    # Nothing on this path is meant to raise. If it does, a crash report would
    # put the address and the error's text in the log.
    _unexpected -> {:error, :connection}
  end

  # Slot 1: waiting for an outbound slot (cleared once it has one). Slot 2:
  # this node had no socket to give.
  defp note(:waiting, node_state), do: :atomics.put(node_state, 1, 1)
  defp note(:acquired, node_state), do: :atomics.put(node_state, 1, 0)
  defp note(:no_socket, node_state), do: :atomics.put(node_state, 2, 1)
  defp note(_event, _node_state), do: :ok

  defp starved?(node_state),
    do: :atomics.get(node_state, 1) == 1 or :atomics.get(node_state, 2) == 1

  @doc false
  # The wording is `SafeFetch`'s and `SafeUrl`'s, pinned by this module's test,
  # as `KilnCMS.Links.External` pins it for the link checker. Text nobody
  # expected is `:connection`: no usable answer, which is never a pass.
  @spec reason(String.t()) :: atom()
  def reason(text) do
    cond do
      String.contains?(text, "could not be resolved") -> :dns
      String.contains?(text, "resolution timed out") -> :dns
      String.starts_with?(text, "blocked") -> :blocked_address
      String.contains?(text, "reason: :timeout") -> :timeout
      true -> :connection
    end
  end

  defp config, do: Application.get_env(:kiln_cms, KilnCMS.Readback, [])
end
