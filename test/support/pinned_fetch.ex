defmodule KilnCMS.Test.PinnedFetch do
  @moduledoc """
  Sends a test's `KilnCMS.SafeFetch` requests down the pinned HTTPS path, with
  a private connection pool, and answers them without opening a connection.

  A `Req.Test` plug can't do this: a request that has one is never given a
  pool. `enable!/3` pins the host names a test expects to one public address,
  and this module is a Req adapter (`req_options/0`, with no plug), so the address
  check, the outbound slot and the request are the real ones and only the
  socket is missing.

  The stub is seen by the whole node, so only those hosts get the address. Any
  other host, which some unrelated code may ask about meanwhile, is unknown
  (`{:error, :nxdomain}`, never a real lookup) and is reported as
  `{:unexpected_host, host}`.

  Each lookup of one of those hosts is reported to the process that called
  `enable!/3`, as `{:lookup, host}`, before it is answered: with the address,
  or by `:resolve`.

  Each request that gets that far is reported to the process that called
  `enable!/3`, as `{:pinned_request, slot}`, with the name of the slot it ran
  on (`nil` if it had none), and as `{:requested_at, ms}`, by
  `System.monotonic_time(:millisecond)`. It is then answered by the function
  given to `enable!/3`. Pass slots of the test's own (`slot/0`); never the
  node's.

  Writes application env, so a test that uses it is `async: false`. Restored
  on exit.
  """

  alias KilnCMS.Webhooks.SafeUrl

  @public_address {93, 184, 216, 34}

  @doc """
  Turns it on for this test, for `hosts`. `answer` gets the `Req.Request` and
  returns the response or the exception.

  `:resolve` answers a lookup of one of `hosts` in place of the address
  (`found/2` gives it). It gets the host as the resolver does, a charlist, and
  runs in the lookup's own process. Anything it waits for must have a limit.
  `:dns_timeout_ms` is how long a lookup may take (3 s).
  """
  @spec enable!([String.t()], (Req.Request.t() -> Req.Response.t() | Exception.t()), keyword()) ::
          :ok
  def enable!(hosts, answer, opts \\ []) when is_list(hosts) and is_function(answer, 1) do
    resolve = Keyword.get(opts, :resolve, &found/1)
    test = self()
    safe_url = Application.get_env(:kiln_cms, SafeUrl, [])

    Application.put_env(
      :kiln_cms,
      SafeUrl,
      Keyword.merge(safe_url,
        resolve_dns: true,
        dns_timeout_ms: Keyword.get(opts, :dns_timeout_ms, 3_000),
        resolver: &resolve(&1, hosts, test, resolve)
      )
    )

    Application.put_env(:kiln_cms, __MODULE__, test: test, answer: answer)

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:kiln_cms, SafeUrl, safe_url)
      Application.delete_env(:kiln_cms, __MODULE__)
    end)
  end

  @doc "A resolver's answer: `addresses`, or the one public address."
  @spec found(charlist(), [:inet.ip_address()]) :: {:ok, tuple()}
  def found(host, addresses \\ [@public_address]),
    do: {:ok, {:hostent, host, [], :inet, 4, addresses}}

  defp resolve(host, hosts, test, resolve) do
    if to_string(host) in hosts do
      send(test, {:lookup, to_string(host)})
      resolve.(host)
    else
      send(test, {:unexpected_host, to_string(host)})
      {:error, :nxdomain}
    end
  end

  @doc "The Req options that route a request here. Replace the caller's with these."
  @spec req_options() :: keyword()
  def req_options, do: [adapter: __MODULE__]

  @doc """
  Runs `attempt` until it gives `{:reached, result}`, and returns `result`.
  For a check with a short deadline, which can pass on a loaded machine before
  the check gets as far as the test needs.

  `attempt` gives `:not_reached` only when that happened. It must go by what
  the test was sent on the way (a lookup, a request), never by what the check
  came to: a wrong result is for the test to fail on, not to try again.
  Where one can be told without having got that far, `attempt` asserts it on
  every try. `reset` is called before each new try, to put back what the last
  one changed. After twelve, the test fails with `what` it never reached.
  """
  @spec reach!(String.t(), (-> term()), (-> {:reached, result} | :not_reached)) :: result
        when result: term()
  def reach!(what, reset, attempt) when is_binary(what), do: reach!(what, reset, attempt, 12)

  defp reach!(what, reset, attempt, tries) do
    case attempt.() do
      {:reached, result} ->
        result

      :not_reached when tries > 1 ->
        reset.()
        reach!(what, reset, attempt, tries - 1)

      :not_reached ->
        ExUnit.Assertions.flunk("in twelve tries, never reached the setup: #{what}")
    end
  end

  @doc """
  Whether the first request sent since `started` was sent within `limit` ms of
  it. If so its lookup, which came in between, took no longer.
  """
  @spec requested_within?(integer(), non_neg_integer()) :: boolean()
  def requested_within?(started, limit) do
    receive do
      {:requested_at, at} when at >= started -> at - started <= limit
    after
      0 -> false
    end
  end

  @doc "Whether this process was sent a message `matches?` is true of. Takes none."
  @spec sent?((term() -> boolean())) :: boolean()
  def sent?(matches?) do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.any?(messages, matches?)
  end

  @doc "A slot name nothing else uses."
  @spec slot() :: atom()
  def slot, do: Module.concat(__MODULE__, "Slot#{System.unique_integer([:positive])}")

  @doc "The Req adapter."
  @spec run(Req.Request.t()) :: {Req.Request.t(), Req.Response.t() | Exception.t()}
  def run(request) do
    config = Application.fetch_env!(:kiln_cms, __MODULE__)
    send(config[:test], {:pinned_request, request.options[:finch][:name]})
    send(config[:test], {:requested_at, System.monotonic_time(:millisecond)})
    {request, config[:answer].(request)}
  end
end
