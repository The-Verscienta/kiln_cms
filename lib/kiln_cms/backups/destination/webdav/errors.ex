defmodule KilnCMS.Backups.Destination.Webdav.Errors do
  @moduledoc """
  What a WebDAV server's answer means (#2222): a fixed table from the
  request's method, the HTTP status and the `WWW-Authenticate` header's
  scheme to an `t:error/0`. Nothing the server wrote is repeated: no body,
  no reason phrase, no header value but a scheme from a fixed set.

    * **permanent** (no retry fixes it; the backup fails this destination at
      once): `401` (a refused login, or a server that asks for Digest,
      Negotiate, NTLM or Bearer instead of Basic), `403`, `412`, `501`
      (the method isn't supported), `507` (out of space or over quota), any
      `3xx` (redirects are never followed), `405` to a `PROPFIND` (the URL
      doesn't answer WebDAV); to a `PUT`, `MKCOL` or `PROPFIND` also `400`,
      `411`, `413`, `414` and `415`, and `409` to a `PUT` (its folder is
      missing) or a `MOVE`; to a `MOVE`, `400`; a certificate that can't be
      verified;
    * **transient** (retried, bounded by `KilnCMS.Backups.Retry`): `408`,
      `423`, `425`, `429`, any other `5xx` (a `502` to a `MOVE` too, whose
      message names a proxy that may be rewriting its `Destination`), every
      other `4xx` (ADR 0069), a connection refused, reset or timed out,
      named by its reason atom only;
    * **not_found**: `404`, the caller's to read (a `DELETE` of nothing is
      done, a listing of a missing folder is empty, a read is an error).

  `MKCOL`'s `405` (already there) and `409` (parent missing) are asked for
  by the caller (the `:expect` option of
  `KilnCMS.Backups.Destination.Webdav.Client.request/4`), and never reach
  this table.
  """

  defmodule Error do
    @moduledoc "A WebDAV request's failure, classified. Carries no secret and nothing the server wrote."
    @enforce_keys [:class, :message]
    defstruct [:class, :message, :status]

    @type t :: %__MODULE__{
            class: :permanent | :transient | :not_found,
            message: String.t(),
            status: non_neg_integer() | nil
          }
  end

  @type error :: Error.t()

  @methods %{
    propfind: "PROPFIND",
    mkcol: "MKCOL",
    put: "PUT",
    get: "GET",
    delete: "DELETE",
    move: "MOVE"
  }

  @body_methods [:put, :mkcol, :propfind]
  @not_basic ~w(digest negotiate ntlm bearer)

  @tls_certificate [
    :bad_certificate,
    :unknown_ca,
    :certificate_expired,
    :certificate_unknown,
    :certificate_revoked,
    :unsupported_certificate,
    :handshake_failure
  ]

  @doc """
  The error a response to `method` (an atom: `:propfind`, `:mkcol`, `:put`,
  `:get`, `:delete`, `:move`) means, or `nil` for a success (`2xx`).
  """
  @spec classify(atom(), non_neg_integer(), [{String.t(), String.t()}]) :: error() | nil
  def classify(_method, status, _headers) when status in 200..299, do: nil

  def classify(_method, 401, headers) do
    if other_scheme?(headers),
      do:
        permanent(
          401,
          "the server asks for an authentication other than Basic (HTTP 401); " <>
            "Kiln signs in with Basic auth only"
        ),
      else: permanent(401, "the server refused the username and password (HTTP 401)")
  end

  def classify(_method, 403, _headers),
    do:
      permanent(
        403,
        "the server refused access (HTTP 403); check the account's permissions on the folder"
      )

  def classify(_method, 404, _headers),
    do: %Error{class: :not_found, status: 404, message: "it is not on the server (HTTP 404)"}

  def classify(:propfind, 405, _headers),
    do: permanent(405, "the URL doesn't answer WebDAV (HTTP 405 to PROPFIND); check the URL")

  def classify(method, 405, _headers),
    do: permanent(405, "the server doesn't allow WebDAV #{name(method)} here (HTTP 405)")

  def classify(:move, 400, _headers),
    do: permanent(400, "the server refused the rename (HTTP 400)")

  # Retried: a proxy's 502 may pass. If it doesn't, the message says what
  # to check.
  def classify(:move, 502, _headers),
    do:
      transient(
        502,
        "the server failed the rename; a proxy in front of it may be changing the scheme " <>
          "or port (HTTP 502)"
      )

  def classify(method, 409, _headers) when method in [:put, :move],
    do:
      permanent(
        409,
        "the server refused the file because a folder above it is missing (HTTP 409)"
      )

  def classify(method, status, _headers)
      when method in @body_methods and status in [400, 411, 414, 415],
      do: permanent(status, "the server refused the request (HTTP #{status})")

  def classify(_method, 413, _headers),
    do:
      permanent(
        413,
        "the server refused the request as too large (HTTP 413); it may limit the size " <>
          "of an upload"
      )

  def classify(_method, 412, _headers),
    do: permanent(412, "the server refused to overwrite the file (HTTP 412)")

  def classify(method, 501, _headers),
    do: permanent(501, "the server doesn't support WebDAV #{name(method)} (HTTP 501)")

  def classify(_method, 507, _headers),
    do:
      permanent(
        507,
        "the server is out of space or the account is over its quota (HTTP 507)"
      )

  def classify(_method, status, _headers) when status in 300..399,
    do: permanent(status, "the URL answered with a redirect (HTTP #{status}); check the URL")

  def classify(_method, 429, _headers),
    do: transient(429, "the server asked to slow down (HTTP 429)")

  def classify(_method, 423, _headers),
    do: transient(423, "the file is locked on the server (HTTP 423)")

  def classify(_method, status, _headers) when status >= 500,
    do: transient(status, "the server failed the request (HTTP #{status})")

  def classify(_method, status, _headers),
    do: transient(status, "the server refused the request (HTTP #{status})")

  @doc """
  A connection failure: a certificate that couldn't be verified is
  permanent; anything else is transient, named by its reason when that is
  an atom.
  """
  @spec transport(term()) :: error()
  def transport(%{reason: reason}), do: transport(reason)

  def transport({:tls_alert, {alert, _description}}) when alert in @tls_certificate,
    do:
      permanent(
        nil,
        "the server's certificate couldn't be verified (self-signed certificates aren't " <>
          "supported yet)"
      )

  def transport({:tls_alert, {alert, _description}} = reason) when is_atom(alert),
    do:
      permanent(
        nil,
        "the TLS handshake with the server failed (#{alert})" <>
          KilnCMS.Crypto.TLS.refusal_hint(:backups, reason)
      )

  def transport(:timeout), do: transient(nil, "the server didn't answer in time")

  def transport(reason) when is_atom(reason),
    do: transient(nil, "couldn't reach the server (#{reason})")

  def transport(_reason), do: transient(nil, "couldn't reach the server")

  @doc """
  What a reason means to `KilnCMS.Backups.Retry`: transient errors are
  retried, permanent ones not, and a missing file is the caller's to
  handle.
  """
  @spec retry_class(term()) :: KilnCMS.Backups.Retry.class()
  def retry_class(%Error{class: :transient}), do: :transient
  def retry_class(%Error{class: :permanent}), do: :permanent
  def retry_class(_other), do: :final

  @doc """
  An error as `Kiln.BackupDestination` answers it: `{:permanent, message}`
  for a permanent one, the message for anything else.
  """
  @spec to_reason(term()) :: term()
  def to_reason(%Error{class: :permanent, message: message}), do: {:permanent, message}
  def to_reason(%Error{message: message}), do: message
  def to_reason(other), do: other

  @doc "`reason` (`to_reason/1`'s) said after `what`: `\"listing db: …\"`."
  @spec step(String.t(), term()) :: term()
  def step(what, %Error{} = error), do: step(what, to_reason(error))
  def step(what, {:permanent, message}), do: {:permanent, "#{what}: #{message}"}
  def step(_what, :deadline), do: :deadline
  def step(what, message) when is_binary(message), do: "#{what}: #{message}"
  def step(_what, other), do: other

  @doc "The first value of header `name` (lowercase), or `nil`."
  @spec header([{String.t(), String.t()}], String.t()) :: String.t() | nil
  def header(headers, name) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  # A challenge with no Basic scheme, and one of the others: the scheme
  # tokens are compared against fixed lists and never repeated.
  defp other_scheme?(headers) do
    schemes =
      for {key, value} <- headers,
          String.downcase(key) == "www-authenticate",
          challenge <- String.split(value, ","),
          do:
            challenge |> String.trim() |> String.split(" ", parts: 2) |> hd() |> String.downcase()

    "basic" not in schemes and Enum.any?(schemes, &(&1 in @not_basic))
  end

  defp name(method), do: Map.get(@methods, method, "request")

  defp permanent(status, message), do: %Error{class: :permanent, status: status, message: message}
  defp transient(status, message), do: %Error{class: :transient, status: status, message: message}
end
