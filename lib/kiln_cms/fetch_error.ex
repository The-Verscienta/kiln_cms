defmodule KilnCMS.FetchError do
  @moduledoc """
  A failed outbound HTTP request, said without quoting the request.

  An HTTP client's error can hold what it was asked to send: Mint refuses a
  request it can't write with `{:invalid_request_target, target}` or
  `{:invalid_header_value, name, value}`. A URL and a header value may each be
  a credential (ADR 0028), so such an error may be neither stored nor logged
  as it is. Every caller that stores or logs one takes its text from here. The
  backup destinations and the backup ping don't: they store sentences of their
  own, which quote no request either.

  It is an allowlist. These are kept, and nothing else is:

    * an atom (`:timeout`), and a socket's `{:shutdown, atom}`;
    * a TLS alert, `{:tls_alert, {alert, text}}`, whose text OTP wrote;
    * `Req`'s, `Finch`'s and `Mint`'s transport and HTTP errors, holding one
      of the above. `describe/1` of a transport error is its `inspect/1`, which
      callers of `KilnCMS.SafeFetch` match on;
    * the status in `{:http_status, status, body}`, `{:http_error, status,
      response}` and `{:not_created, status}`, without the answer, and the
      number in `{:wrong_size, bytes}` and `{:rate_limited, retry_after_ms}`;
    * the tag of a `{tag, reason}`, and as much of the reason as is kept by
      these rules.

  Any other reason is cut down to its tag, and any other exception to its
  module, with its `:reason` when that is an atom. So a payload that a later
  version of a client adds is dropped too.

  It only governs what this release writes. During a rolling upgrade a node on
  an older release can still store a quoted request after the data migration
  that cleaned the stored ones (`20261227160000_drop_quoted_requests_from_stored_errors`).
  """

  @transport_errors [Req.TransportError, Finch.TransportError, Mint.TransportError]
  @client_errors [Req.HTTPError, Finch.HTTPError, Finch.Error, Mint.HTTPError]
  # The most `crash_message/2` says.
  @message_length 300
  @status_tags [:http_status, :http_error, :not_created, :wrong_size, :rate_limited]

  @doc """
  `error` as text to store or log: `inspect/1` of `strip/1`'s answer.

      iex> KilnCMS.FetchError.describe(%Req.TransportError{reason: :timeout})
      "%Req.TransportError{reason: :timeout}"

      iex> KilnCMS.FetchError.describe(
      ...>   %Req.HTTPError{protocol: :http1, reason: {:invalid_request_target, "/a b"}}
      ...> )
      "%Req.HTTPError{protocol: :http1, reason: :invalid_request_target}"
  """
  @spec describe(term()) :: String.t()
  def describe(error), do: error |> strip() |> inspect()

  @doc """
  `error` in words, for a person: a client error's own message, and
  `describe/1` of anything else.
  """
  @spec message(term()) :: String.t()
  def message(error) do
    case strip(error) do
      %module{} = kept when module in @transport_errors or module in @client_errors ->
        Exception.message(kept)

      kept ->
        inspect(kept)
    end
  end

  @doc """
  What a plugin's callback raised, threw or exited with (`kind` and `reason`
  as `catch` gives them), as text to store, log or show: an HTTP client's own
  message, and the kind of anything else. A plugin that calls `Req.get!/2`
  raises the client's error, and what else it raises can quote its request too.
  `mix kiln.plugins.doctor` shows a plugin's author more: `crash_message/2`.
  """
  @spec crash(:error | :exit | :throw, term()) :: String.t()
  def crash(:error, reason), do: :error |> Exception.normalize(reason, []) |> message()
  def crash(kind, reason), do: "#{kind}: #{describe(reason)}"

  @doc """
  `crash/2` with an exception's own message, or the term thrown or exited
  with, on one line of at most #{@message_length} characters. Whatever is or
  holds an HTTP client's error (a `MatchError` on what `Req.get/2` answered)
  still reads as `crash/2` says it.

  For a plugin's author at a terminal, `mix kiln.plugins.doctor`, and nothing
  that stores, logs or shows it elsewhere.
  """
  @spec crash_message(:error | :exit | :throw, term()) :: String.t()
  def crash_message(kind, reason) do
    cond do
      client_error_in?(reason) -> crash(kind, reason)
      kind == :error -> :error |> Exception.normalize(reason, []) |> Exception.message() |> line()
      true -> line("#{kind}: #{inspect(reason, limit: 5, printable_limit: 80)}")
    end
  end

  defp line(text) do
    text = text |> String.split() |> Enum.join(" ")

    if String.length(text) > @message_length,
      do: String.slice(text, 0, @message_length - 1) <> "…",
      else: text
  end

  defp client_error_in?(%module{})
       when module in @transport_errors or module in @client_errors,
       do: true

  defp client_error_in?(%_module{} = struct),
    do: struct |> Map.from_struct() |> client_error_in?()

  defp client_error_in?(map) when is_map(map), do: map |> Map.to_list() |> client_error_in?()
  defp client_error_in?([head | tail]), do: client_error_in?(head) or client_error_in?(tail)

  defp client_error_in?(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> client_error_in?()

  defp client_error_in?(_term), do: false

  @doc """
  `error` with everything that isn't on the allowlist dropped. A `Req` error
  keeps its struct, so a caller can still match on it.
  """
  @spec strip(term()) :: term()
  def strip(error) when is_atom(error), do: error

  def strip(%module{reason: reason}) when module in @transport_errors,
    do: struct(module, reason: strip_reason(reason))

  def strip(%Req.HTTPError{protocol: protocol, reason: reason}),
    do: %Req.HTTPError{protocol: atom(protocol), reason: strip_reason(reason)}

  def strip(%Finch.Error{reason: reason}), do: %Finch.Error{reason: strip_reason(reason)}

  # As `Req` makes of them. Their own `message/1` asks `:module` for the text of
  # a reason, which it has for the whole one only, and raises for a tag.
  def strip(%module{reason: reason} = error) when module in @client_errors do
    protocol = if error.module == Mint.HTTP2, do: :http2, else: :http1
    %Req.HTTPError{protocol: protocol, reason: strip_reason(reason)}
  end

  def strip(%module{} = error) do
    case Map.get(error, :reason) do
      reason when is_atom(reason) and not is_nil(reason) -> {module, reason}
      _absent_or_payload -> module
    end
  end

  def strip(reason), do: strip_reason(reason)

  @doc """
  `strip/1`, for an HTTP client's own error only; anything else comes back as
  it is. For a caller whose error may come from somewhere else, and has rules
  of its own for that.
  """
  @spec strip_client(term()) :: term()
  def strip_client(%module{} = error)
      when module in @transport_errors or module in @client_errors,
      do: strip(error)

  def strip_client(error), do: error

  @doc "`strip/1` on the reason of an `{:error, reason}`; any other result as it is."
  @spec strip_result(result) :: result | {:error, term()} when result: term()
  def strip_result({:error, reason}), do: {:error, strip(reason)}
  def strip_result(result), do: result

  defp strip_reason(reason) when is_atom(reason), do: reason
  defp strip_reason({:shutdown, reason}) when is_atom(reason), do: {:shutdown, reason}

  # OTP gives an alert's text as a charlist.
  defp strip_reason({:tls_alert, {alert, text}} = reason)
       when is_atom(alert) and (is_list(text) or is_binary(text)),
       do: reason

  defp strip_reason({tag, status}) when tag in @status_tags and is_integer(status),
    do: {tag, status}

  defp strip_reason({tag, status, _answer}) when tag in @status_tags and is_integer(status),
    do: {tag, status}

  defp strip_reason(%_module{} = error), do: strip(error)

  # A crash's exit reason: the exception, without the stacktrace.
  defp strip_reason({%_module{} = error, stacktrace}) when is_list(stacktrace), do: strip(error)

  # `{:part_crashed, reason}`, `{:site_storage, reason}`: the reason goes too
  # when nothing of it may stay.
  defp strip_reason({tag, reason}) when is_atom(tag) do
    case strip_reason(reason) do
      :unnamed_error -> tag
      kept -> {tag, kept}
    end
  end

  defp strip_reason(reason)
       when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)),
       do: elem(reason, 0)

  defp strip_reason(_reason), do: :unnamed_error

  defp atom(value) when is_atom(value), do: value
  defp atom(_value), do: nil
end
