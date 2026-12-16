defmodule KilnCMS.Backups.Destination.Webdav.Client do
  @moduledoc """
  One WebDAV destination's requests (#2222): built, sent, classified and
  retried here, and nowhere else.

    * **Built** from the parsed target (`KilnCMS.Backups.Destination.Webdav.Target`)
      and checked names only, with Basic auth, no redirects, no Req retry,
      no compression and no body decoding (`req_options/6`, a value a test
      can read).
    * **Sent** to the address the host was pinned to when the client was
      made (`Target.pin/2`), with SNI, the certificate's host name check and
      the `Host` header pointed back at the name
      (KilnCMS.SafeFetch's connect_target and host_header).
      A self-signed certificate is not accepted.
    * **Read** into memory only up to a bound: 8 MiB for an XML answer, the
      file's own size for a download, which is written to disk as it
      arrives.
    * **Classified** by `KilnCMS.Backups.Destination.Webdav.Errors`.
    * **Retried** by `KilnCMS.Backups.Retry` when transient, never past the
      call's deadline.

  Each request emits `[:kiln_cms, :backups, :webdav, :request]` with the
  `duration` (native units) and the `operation`, `method`, `status` and
  `class` of its outcome: never a URL, a header or a body.

  The struct holds the password for the length of one adapter call, in the
  calling process; its `Inspect` shows only the target.
  """

  alias KilnCMS.Backups.Destination.Webdav.{Errors, Target}
  alias KilnCMS.Backups.Destination.Webdav.Errors.Error
  alias KilnCMS.Backups.Retry
  alias KilnCMS.SafeFetch

  @derive {Inspect, only: [:target]}
  @enforce_keys [:target, :username, :password]
  defstruct [
    :target,
    :username,
    :password,
    :pinned,
    :deadline,
    receive_timeout: 300_000,
    connect_timeout: 10_000
  ]

  @type t :: %__MODULE__{
          target: Target.t(),
          username: String.t(),
          password: String.t(),
          pinned: :inet.ip_address() | nil,
          deadline: integer() | nil,
          receive_timeout: pos_integer(),
          connect_timeout: pos_integer()
        }

  @type response :: %{
          status: non_neg_integer(),
          headers: [{String.t(), String.t()}],
          body: binary()
        }

  @event [:kiln_cms, :backups, :webdav, :request]

  # An answer read into memory: 8 MiB (a 1,000-file listing is well under
  # 1 MiB), and an error answer to a download at most 64 KiB, never read.
  @max_body 8 * 1024 * 1024
  @error_body 64 * 1024

  @methods %{
    propfind: "PROPFIND",
    mkcol: "MKCOL",
    put: :put,
    get: :get,
    delete: :delete,
    move: "MOVE"
  }

  @doc "The telemetry event each request emits."
  @spec event() :: [atom()]
  def event, do: @event

  @doc """
  A client for `target` with the login, pinned now. `opts`: `:deadline` (a
  monotonic instant every retry stays clear of).
  """
  @spec new(Target.t(), String.t(), String.t(), keyword()) ::
          {:ok, t()} | {:error, String.t() | {:permanent, String.t()}}
  def new(%Target{} = target, username, password, opts \\ []) do
    with {:ok, pinned} <- Target.pin(target) do
      {:ok,
       %__MODULE__{
         target: target,
         username: username,
         password: password,
         pinned: pinned,
         deadline: Keyword.get(opts, :deadline),
         receive_timeout: Keyword.get(config(), :receive_timeout_ms, 300_000),
         connect_timeout: Keyword.get(config(), :connect_timeout_ms, 10_000)
       }}
    end
  end

  @doc """
  `request/5`, retried while transient (`KilnCMS.Backups.Retry`), within the
  client's deadline. `{:error, :deadline}` when the next retry would not fit.
  """
  @spec call(t(), atom(), String.t(), keyword()) :: {:ok, response()} | {:error, term()}
  def call(client, method, url, opts \\ []),
    do: retry(client, fn -> request(client, method, url, opts) end)

  @doc "`fun` (answering like `request/4`) retried while transient, within the client's deadline."
  @spec retry(t(), (-> {:ok, term()} | {:error, term()})) :: {:ok, term()} | {:error, term()}
  def retry(%__MODULE__{deadline: deadline}, fun),
    do: Retry.run(fun, &Errors.retry_class/1, deadline: deadline)

  @doc """
  One request: `{:ok, response}` for a `2xx` or a status in `opts[:expect]`,
  else the classified error (`KilnCMS.Backups.Destination.Webdav.Errors`).

  `opts`: `:headers`, `:body`, `:expect` (statuses the caller reads itself),
  `:operation` (for telemetry, the method by default), and `:into`, a
  function given each chunk of a `2xx` answer's body instead of buffering
  it (`fun.(chunk)` answering `:ok` or `{:error, reason}`, which stops the
  read).
  """
  @spec request(t(), atom(), String.t(), keyword()) ::
          {:ok, response()} | {:error, Error.t() | term()}
  def request(%__MODULE__{} = client, method, url, opts \\ []) do
    started = System.monotonic_time()
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body)

    result =
      case KilnCMS.Crypto.TLS.plaintext_refusal(:backups, url) do
        nil ->
          client
          |> req_options(method, url, headers, body, Keyword.get(opts, :into))
          |> Req.request()
          |> response(method, Keyword.get(opts, :expect, []))

        refusal ->
          {:error, %Error{class: :permanent, status: nil, message: refusal}}
      end

    emit(started, Keyword.get(opts, :operation, method), method, result)
    result
  end

  @doc false
  # The options a request is sent with, as a value: what a `Req.Test` stub
  # can't see (the pinned address, SNI, the certificate check) is asserted
  # on this. `config :kiln_cms, KilnCMS.Backups.Destination.Webdav,
  # req_options:` is merged last, a nested `connect_options` key by key,
  # so the test env can route requests to a stub or trust a test CA
  # without dropping the rest.
  @spec req_options(t(), atom(), String.t(), [{String.t(), String.t()}], term(), term()) ::
          keyword()
  def req_options(%__MODULE__{} = client, method, url, headers, body, into \\ nil) do
    pinned = SafeFetch.connect_target(url, client.pinned, client.connect_timeout, :backups)

    [
      method: Map.fetch!(@methods, method),
      headers: SafeFetch.host_header(url, client.pinned) ++ headers,
      body: body,
      auth: {:basic, client.username <> ":" <> client.password},
      redirect: false,
      retry: false,
      decode_body: false,
      compressed: false,
      raw: true,
      receive_timeout: receive_timeout(client),
      into: collector(into)
    ]
    |> Keyword.merge(pinned)
    |> merge(Keyword.get(config(), :req_options, []))
    |> then(&KilnCMS.Crypto.TLS.req_finalize(:backups, url, &1))
  end

  defp merge(options, overrides) do
    Keyword.merge(options, overrides, fn
      :connect_options, ours, theirs ->
        Keyword.merge(ours, theirs, fn
          :transport_opts, a, b -> Keyword.merge(a, b)
          _key, _a, b -> b
        end)

      _key, _ours, theirs ->
        theirs
    end)
  end

  defp receive_timeout(%__MODULE__{deadline: nil, receive_timeout: timeout}), do: timeout

  defp receive_timeout(%__MODULE__{deadline: deadline, receive_timeout: timeout}),
    do: max(min(timeout, deadline - now()), 1_000)

  # A body is read into memory up to a bound, and a `2xx` download goes to
  # `into` as it arrives: an admin-chosen host can't make a backup buffer
  # what it likes.
  defp collector(nil), do: capped(@max_body)

  defp collector(into) when is_function(into, 1) do
    fn {:data, data}, {request, response} ->
      cond do
        response.status not in 200..299 ->
          capped(@error_body).({:data, data}, {request, response})

        match?({:failed, _reason}, response.body) ->
          {:halt, {request, response}}

        true ->
          pass_on(into.(data), request, response)
      end
    end
  end

  defp pass_on(:ok, request, response), do: {:cont, {request, response}}

  defp pass_on({:error, reason}, request, response),
    do: {:halt, {request, %{response | body: {:failed, reason}}}}

  defp capped(limit) do
    fn {:data, data}, {request, response} ->
      body = to_string_body(response.body) <> data

      if byte_size(body) > limit,
        do: {:halt, {request, %{response | body: {:too_large, limit}}}},
        else: {:cont, {request, %{response | body: body}}}
    end
  end

  defp to_string_body(body) when is_binary(body), do: body
  defp to_string_body(_body), do: ""

  # A refusal's page is never read anyway: past the cap, its status alone
  # says what it means (a `403` with a large page is still "refused").
  defp response(
         {:ok, %Req.Response{body: {:too_large, _limit}, status: status} = response},
         method,
         expect
       )
       when status not in 200..299,
       do: response({:ok, %{response | body: ""}}, method, expect)

  defp response({:ok, %Req.Response{body: {:too_large, limit}} = response}, _method, _expect) do
    {:error,
     %Error{
       class: :transient,
       status: response.status,
       message: "the server's answer was larger than the #{limit} bytes expected; it was cut off"
     }}
  end

  defp response({:ok, %Req.Response{body: {:failed, reason}}}, _method, _expect),
    do: {:error, reason}

  defp response({:ok, %Req.Response{status: status} = response}, method, expect) do
    headers = Req.get_headers_list(response)

    if status in expect,
      do: {:ok, %{status: status, headers: headers, body: to_string_body(response.body)}},
      else: classified(method, status, headers, response.body)
  end

  defp response({:error, exception}, _method, _expect), do: {:error, Errors.transport(exception)}

  defp classified(method, status, headers, body) do
    case Errors.classify(method, status, headers) do
      nil -> {:ok, %{status: status, headers: headers, body: to_string_body(body)}}
      %Error{} = error -> {:error, error}
    end
  end

  defp emit(started, operation, method, result) do
    {status, class} =
      case result do
        {:ok, %{status: status}} -> {status, :ok}
        {:error, %Error{status: status, class: class}} -> {status, class}
        {:error, _other} -> {nil, :failed}
      end

    :telemetry.execute(@event, %{duration: System.monotonic_time() - started}, %{
      operation: operation,
      method: method,
      status: status,
      class: class
    })
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp config, do: Application.get_env(:kiln_cms, KilnCMS.Backups.Destination.Webdav, [])
end
