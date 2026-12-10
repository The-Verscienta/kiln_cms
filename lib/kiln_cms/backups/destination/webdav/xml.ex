defmodule KilnCMS.Backups.Destination.Webdav.Xml do
  @moduledoc """
  The one WebDAV XML answer a WebDAV destination reads (#2222), a
  `PROPFIND`'s `207 Multi-Status`, parsed defensively: the server is an
  admin-chosen host, so its answer is untrusted input.

  Every body is size-capped (8 MiB) and passes
  `KilnCMS.Xml.check_name_budget/2` before `xmerl` sees it (no DTD, no atoms
  minted past the budget). It is parsed namespace-aware, so `DAV:` is found
  under any prefix a server picks (`d:`, `D:`, Apache's `lp1:`, or a default
  namespace with none). Only three properties are read, and only from a
  `propstat` whose status is `200`: `getcontentlength`, `getlastmodified`
  and whether `resourcetype` holds a `collection`. Everything read is a
  string or an integer: nothing becomes an atom. A body that doesn't parse
  is `{:error, :malformed}`.
  """

  import SweetXml, only: [sigil_x: 2]

  @max_bytes 8 * 1024 * 1024
  @max_names 64
  @dav "DAV:"

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  @type entry :: %{
          href: String.t(),
          bytes: integer() | nil,
          mtime: DateTime.t() | nil,
          collection?: boolean()
        }

  @doc "The body of every `PROPFIND` sent: the three properties read."
  @spec propfind_body() :: String.t()
  def propfind_body do
    ~s(<?xml version="1.0" encoding="utf-8"?>) <>
      ~s(<d:propfind xmlns:d="DAV:"><d:prop>) <>
      "<d:getcontentlength/><d:getlastmodified/><d:resourcetype/>" <>
      "</d:prop></d:propfind>"
  end

  @doc """
  The entries of a `207 Multi-Status` body: each `response`'s `href` as the
  server wrote it, and its size, modification time and collection flag
  from its `200` propstat. A size that is missing or no integer is `nil`,
  and so is a time that is missing or not an RFC 1123 date.
  """
  @spec multistatus(binary()) :: {:ok, [entry()]} | {:error, :malformed}
  def multistatus(body) do
    with {:ok, doc} <- parse(body),
         true <- root?(doc) do
      {:ok, doc |> SweetXml.xpath(ns(~x"/d:multistatus/d:response"l)) |> Enum.map(&entry/1)}
    else
      _ -> {:error, :malformed}
    end
  end

  defp root?(doc), do: SweetXml.xpath(doc, ns(~x"count(/d:multistatus)"i)) == 1

  defp entry(response) do
    href = SweetXml.xpath(response, ns(~x"./d:href/text()"s))

    found =
      response
      |> SweetXml.xpath(ns(~x"./d:propstat"l))
      |> Enum.filter(&ok_status?(SweetXml.xpath(&1, ns(~x"./d:status/text()"s))))

    %{
      href: String.trim(href),
      bytes: found |> first(~x"./d:prop/d:getcontentlength/text()"s) |> integer(),
      mtime: found |> first(~x"./d:prop/d:getlastmodified/text()"s) |> http_date(),
      collection?:
        Enum.any?(
          found,
          &(SweetXml.xpath(&1, ns(~x"count(./d:prop/d:resourcetype/d:collection)"i)) > 0)
        )
    }
  end

  defp first(propstats, path) do
    Enum.find_value(propstats, fn propstat ->
      case SweetXml.xpath(propstat, ns(path)) do
        "" -> nil
        value -> value
      end
    end)
  end

  # `HTTP/1.1 200 OK`: the code alone is read.
  defp ok_status?(status) do
    case String.split(String.trim(status), " ", parts: 3) do
      [_version, "200" | _rest] -> true
      _other -> false
    end
  end

  defp ns(path), do: SweetXml.add_namespace(path, "d", @dav)

  defp integer(nil), do: nil

  defp integer(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} when n >= 0 -> n
      _other -> nil
    end
  end

  @doc """
  An RFC 1123 date (`Sun, 06 Nov 1994 08:49:37 GMT`, what `getlastmodified`
  holds) as a UTC `DateTime`, or `nil`.
  """
  @spec http_date(String.t() | nil) :: DateTime.t() | nil
  def http_date(value) when is_binary(value) do
    with [_, day, month, year, hh, mm, ss] <-
           Regex.run(
             ~r/\A\w{3}, (\d{1,2}) (\w{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT\z/,
             String.trim(value)
           ),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == month)),
         {:ok, date} <-
           NaiveDateTime.new(
             String.to_integer(year),
             index + 1,
             String.to_integer(day),
             String.to_integer(hh),
             String.to_integer(mm),
             String.to_integer(ss)
           ) do
      DateTime.from_naive!(date, "Etc/UTC")
    else
      _ -> nil
    end
  end

  def http_date(_value), do: nil

  defp parse(body)
       when is_binary(body) and byte_size(body) > 0 and byte_size(body) <= @max_bytes do
    with :ok <- KilnCMS.Xml.check_name_budget(body, @max_names) do
      {:ok, SweetXml.parse(body, dtd: :none, quiet: true, namespace_conformant: true)}
    end
  rescue
    # xmerl raises and exits on malformed input; any of it is "not XML".
    _error -> {:error, :malformed}
  catch
    :exit, _reason -> {:error, :malformed}
  end

  defp parse(_body), do: {:error, :malformed}
end
