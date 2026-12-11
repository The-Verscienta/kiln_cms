defmodule KilnCMS.Backups.Destination.Webdav.Target do
  @moduledoc """
  Where a WebDAV destination's files go (#2222), read from its settings
  without contacting anything, and whether it may go there at all.

  Settings:

    * `url` — the folder's `https://` URL, e.g.
      `https://cloud.example.com/remote.php/dav/files/alice/Backups`. Never
      `http://`, whatever is listed: Basic auth would send the password in
      the clear. No user or password in it (they have fields of their own),
      no query and no fragment. The host is a DNS name or an IP literal; an
      unlisted one is no `localhost`, `.local`, `.internal` or metadata
      name, and no private, loopback or link-local literal; one
      `BACKUP_WEBDAV_PRIVATE_HOSTS` lists (an exact, case-insensitive name)
      may be private or loopback, never link-local or metadata
      (`KilnCMS.Backups.Destination.HostPolicy`, ADR 0069). The port is 443
      unless the URL names one. The path's segments, percent-decoded and
      put in composed Unicode form (NFC), follow
      `KilnCMS.Backups.Destination.RemotePath.folder_segments/2`: letters
      and digits of any script, `. _ - + @ ,` and the space. An encoded `/`
      or NUL, or a `%` sequence that isn't UTF-8 text, is refused. A path
      pasted with raw spaces or accented letters (`…/Sauvegardes Société`)
      is read as if it were percent-encoded;
    * `username` — no `:` (Basic auth can't carry one) and no control
      character, at most 255 bytes.

  The username is part of where a destination writes: two accounts on one
  server see different folders under the same URL path (a Nextcloud's
  `remote.php/webdav/`), so `location/1` carries it.

  Every URL a call sends to is built here from the parsed target and
  checked names (`collection_url/2`, `file_url/3`), never from the stored
  string or from a listing's hrefs: segments are percent-encoded, every
  character but the unreserved ones.
  """

  alias KilnCMS.Backups.Destination.{HostPolicy, RemotePath}

  @enforce_keys [:host, :port, :username, :segments]
  defstruct [:host, :port, :username, :segments]

  @type t :: %__MODULE__{
          host: String.t(),
          port: 1..65_535,
          username: String.t(),
          segments: [String.t()]
        }

  @type location :: {:webdav, String.t(), non_neg_integer(), String.t(), [String.t()]}

  @wording [env: "BACKUP_WEBDAV_PRIVATE_HOSTS", noun: "the host"]
  @host ~r/\A(?:[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*\.?|[0-9A-Fa-f:.]+)\z/
  @scheme_authority ~r/\A([A-Za-z][A-Za-z0-9+.-]*:\/\/[^\/?#]*)(.*)\z/s
  @bad_percent ~r/%(?![0-9A-Fa-f]{2})/

  @doc """
  The hosts `BACKUP_WEBDAV_PRIVATE_HOSTS` lists, lowercased: the only ones a
  WebDAV destination may reach on a private or loopback address. Its own
  list: a host S3's or SFTP's lists name is not opened here.
  """
  @spec private_hosts() :: [String.t()]
  def private_hosts, do: HostPolicy.private_hosts(KilnCMS.Backups.Destination.Webdav)

  @doc "How refusals are worded for a WebDAV destination."
  @spec wording() :: HostPolicy.wording()
  def wording, do: @wording

  @doc "The settings as a target, or `{:error, message}`. See the moduledoc."
  @spec parse(map(), [String.t()]) :: {:ok, t()} | {:error, String.t()}
  def parse(settings, listed \\ private_hosts()) when is_map(settings) do
    with {:ok, uri} <- uri(settings["url"]),
         :ok <- https(uri),
         :ok <- bare(uri),
         {:ok, host} <- host(uri.host),
         {:ok, port} <- port(uri.port),
         {:ok, segments} <- path(uri.path),
         {:ok, username} <- username(settings["username"]),
         :ok <- HostPolicy.check_host(host, host in listed, @wording) do
      {:ok, %__MODULE__{host: host, port: port, username: username, segments: segments}}
    end
  end

  @doc """
  The address to connect to (`HostPolicy.pin/3`): `{:ok, address}`,
  `{:ok, nil}` with DNS resolution off, `{:error, {:permanent, message}}`
  when an address is not allowed, or `{:error, message}` when the name does
  not resolve.
  """
  @spec pin(t(), [String.t()]) ::
          {:ok, :inet.ip_address() | nil} | {:error, String.t() | {:permanent, String.t()}}
  def pin(%__MODULE__{host: host}, listed \\ private_hosts()),
    do: HostPolicy.pin(host, host in listed, @wording)

  @doc """
  Where `settings` write, normalized for
  `KilnCMS.Backups.Destination.overlap?/2`: `{:webdav, host, port,
  username, segments}`, the host lowercased with no trailing dot or
  brackets, the port 443 when none is given (0 when unreadable), and the
  path's segments percent-decoded and in NFC. Read from the settings as
  stored, valid or not, and never raising: a segment that doesn't decode to
  text is kept as written.

  A Nextcloud or ownCloud folder has two URLs:
  `/remote.php/webdav/<folder>` and `/remote.php/dav/files/<username>/<folder>`.
  The first is read as the second, so the two spellings of one folder
  overlap.
  """
  @spec location(map()) :: location()
  def location(settings) when is_map(settings) do
    {host, port, segments} = read(settings["url"])
    username = settings["username"] |> to_string() |> String.trim()
    {:webdav, host, port, username, canonical(segments, username)}
  end

  @doc "`https://user@host[:port]/path`, for people to read: the URL as decoded."
  @spec describe(map()) :: String.t()
  def describe(settings) when is_map(settings) do
    {host, port, segments} = read(settings["url"])
    username = settings["username"] |> to_string() |> String.trim()
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    port = if port in [443, 0], do: "", else: ":#{port}"
    user = if username == "", do: "", else: username <> "@"
    "https://#{user}#{host}#{port}/#{Enum.join(segments, "/")}"
  end

  @doc "The URL of the base folder (`[]`) or a folder under it, with a trailing `/`."
  @spec collection_url(t(), [String.t()]) :: String.t()
  def collection_url(%__MODULE__{} = target, below \\ []),
    do: origin(target) <> encode_path(target.segments ++ below) <> "/"

  @doc "The URL of the file `name` in `subdir`."
  @spec file_url(t(), String.t(), String.t()) :: String.t()
  def file_url(%__MODULE__{} = target, subdir, name),
    do: origin(target) <> encode_path(target.segments ++ [subdir, name])

  @doc """
  The URL of the folder made of `segments`, from the server's root, with a
  trailing `/` (`"https://host/"` for none).
  """
  @spec path_url(t(), [String.t()]) :: String.t()
  def path_url(%__MODULE__{} = target, segments),
    do: origin(target) <> encode_path(segments) <> "/"

  @doc "`https://host[:port]`, from the parsed target."
  @spec origin(t()) :: String.t()
  def origin(%__MODULE__{host: host, port: port}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    if port == 443, do: "https://" <> host, else: "https://#{host}:#{port}"
  end

  @doc "Each folder from the server's root down to the base, as segment lists: `[]` first."
  @spec ancestors(t()) :: [[String.t()]]
  def ancestors(%__MODULE__{segments: segments}),
    do: [[] | Enum.scan(segments, [], &(&2 ++ [&1]))]

  @doc """
  The decoded segments of `href` (a listing's path or full URL), or `:error`
  when it isn't a path of text. A full URL's scheme, host and query are
  dropped: only its path is compared, and nothing is built from it.
  """
  @spec href_segments(String.t()) :: {:ok, [String.t()]} | :error
  def href_segments(href) when is_binary(href) do
    path =
      case URI.new(String.trim(href)) do
        {:ok, %URI{path: path}} when is_binary(path) -> path
        {:ok, %URI{path: nil}} -> "/"
        {:error, _part} -> href |> String.trim() |> String.split(["?", "#"]) |> hd()
      end

    path
    |> String.split("/", trim: true)
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
      case decode(raw) do
        {:ok, segment} -> {:cont, {:ok, [segment | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, segments} -> {:ok, Enum.reverse(segments)}
      :error -> :error
    end
  end

  def href_segments(_href), do: :error

  defp encode_path(segments),
    do: Enum.map_join(segments, &("/" <> URI.encode(&1, fn c -> URI.char_unreserved?(c) end)))

  ## Reading the URL

  # `URI.new/1` on the string as typed first. Only when that fails, on a
  # raw space or a raw non-ASCII letter in the path, is the path
  # percent-encoded and the whole parsed again; the scheme, host, port and
  # userinfo must then read as they did on their own, so the encoding never
  # changes where the URL points.
  defp uri(url) when is_binary(url) do
    url = String.trim(url)

    cond do
      url == "" ->
        {:error, "the URL is missing"}

      not String.valid?(url) ->
        {:error, "the URL must be text"}

      true ->
        case URI.new(url) do
          {:ok, uri} -> {:ok, uri}
          {:error, _part} -> reencoded(url)
        end
    end
  end

  defp uri(_url), do: {:error, "the URL is missing"}

  defp reencoded(url) do
    with [_, front, rest] <- Regex.run(@scheme_authority, url),
         {:ok, alone} <- URI.new(front),
         encoded =
           URI.encode(rest, &(URI.char_reserved?(&1) or URI.char_unreserved?(&1) or &1 == ?%)),
         {:ok, uri} <- URI.new(front <> encoded),
         true <- same_place?(alone, uri) do
      {:ok, uri}
    else
      _ -> {:error, not_a_url()}
    end
  end

  defp same_place?(a, b),
    do:
      a.scheme == b.scheme and a.host == b.host and a.port == b.port and
        a.userinfo == b.userinfo

  defp not_a_url,
    do:
      "the URL must be a folder's https:// URL, e.g. " <>
        "https://cloud.example.com/remote.php/dav/files/alice/Backups"

  defp https(%URI{scheme: "https"}), do: :ok

  defp https(%URI{scheme: "http"}),
    do:
      {:error,
       "the URL must use https:// (Basic auth over http:// would send the password in the clear)"}

  defp https(_uri), do: {:error, not_a_url()}

  defp bare(%URI{userinfo: userinfo}) when is_binary(userinfo),
    do: {:error, "the URL must not hold a username or password; use the fields for them"}

  defp bare(%URI{query: query, fragment: fragment}) when is_binary(query) or is_binary(fragment),
    do: {:error, "the URL must not have a query (?…) or a fragment (#…)"}

  defp bare(_uri), do: :ok

  defp host(host) when is_binary(host) and host != "" do
    host = String.downcase(host)

    cond do
      not Regex.match?(@host, host) or byte_size(host) > 253 ->
        {:error, "the URL's host must be a host name or an IP address"}

      String.contains?(host, ":") and not HostPolicy.ip_literal?(host) ->
        {:error, "the URL's host must be a host name or an IP address"}

      true ->
        {:ok, String.trim_trailing(host, ".")}
    end
  end

  defp host(_host), do: {:error, not_a_url()}

  defp port(port) when is_integer(port) and port in 1..65_535, do: {:ok, port}
  defp port(_port), do: {:error, "the URL's port must be a number from 1 to 65535"}

  defp path(path) when path in [nil, ""], do: {:ok, []}

  # A trailing `/` is the folder itself; an empty segment inside the path
  # (`/a//b`) is refused by `RemotePath.folder_segments/2`.
  defp path(path) when is_binary(path) do
    inner = path |> String.trim_leading("/") |> String.trim_trailing("/")
    raws = if inner == "", do: [], else: String.split(inner, "/")

    if Regex.match?(@bad_percent, path) do
      {:error, "the URL's path has a % that isn't followed by two hex digits"}
    else
      with {:ok, decoded} <- decode_all(raws),
           {:ok, ^decoded} <- folder_segments(decoded) do
        {:ok, decoded}
      else
        {:ok, _trimmed} ->
          {:error, "the URL's path must not have a space at the start or end of a folder name"}

        {:error, _message} = error ->
          error
      end
    end
  end

  # `folder_segments/2` trims the ends of the path it is given: an encoded
  # space there (`/a%20`) would be dropped from the URL, so a path that
  # reads back otherwise than it was decoded is refused above.
  defp folder_segments(decoded),
    do: RemotePath.folder_segments("/" <> Enum.join(decoded, "/"), "the URL's path")

  # Each segment decoded and composed (NFC). A `/` or NUL that only an
  # encoding could put in a segment is refused, as is a `%` sequence that
  # isn't UTF-8 text.
  defp decode_all(raws) do
    Enum.reduce_while(raws, {:ok, []}, fn raw, {:ok, acc} ->
      case decode_one(raw) do
        {:ok, segment} -> {:cont, {:ok, [segment | acc]}}
        {:error, _message} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, segments} -> {:ok, Enum.reverse(segments)}
      error -> error
    end
  end

  defp decode_one(raw) do
    case decode(raw) do
      {:ok, segment} ->
        if String.contains?(segment, ["/", <<0>>]),
          do: {:error, "the URL's path must not hold an encoded / or NUL"},
          else: {:ok, nfc(segment)}

      :error ->
        {:error, "the URL's path must be text"}
    end
  end

  defp decode(raw) do
    decoded = URI.decode(raw)
    if String.valid?(decoded), do: {:ok, decoded}, else: :error
  rescue
    ArgumentError -> :error
  end

  defp nfc(segment) do
    case :unicode.characters_to_nfc_binary(segment) do
      normalized when is_binary(normalized) -> normalized
      _error -> segment
    end
  end

  defp username(username) when is_binary(username) do
    username = String.trim(username)

    cond do
      username == "" ->
        {:error, "the username is missing"}

      byte_size(username) > 255 ->
        {:error, "the username is too long"}

      not String.valid?(username) ->
        {:error, "the username must be text"}

      username =~ ~r/[\x00-\x1f\x7f:]/u ->
        {:error, "the username must not contain : or control characters"}

      true ->
        {:ok, username}
    end
  end

  defp username(_username), do: {:error, "the username is missing"}

  ## Location, tolerant

  defp read(url) do
    case loose_uri(url) do
      {:ok, %URI{host: host, port: port, path: path}} when is_binary(host) ->
        host =
          host
          |> String.downcase()
          |> String.trim_trailing(".")
          |> String.trim_leading("[")
          |> String.trim_trailing("]")

        {host, if(is_integer(port), do: port, else: 0), loose_segments(path)}

      _invalid ->
        {"", 0, []}
    end
  end

  defp loose_uri(url) when is_binary(url) do
    url = String.trim(url)

    with {:error, _} <- URI.new(url),
         {:error, _} <- reencoded(url) do
      :error
    end
  rescue
    _error -> :error
  end

  defp loose_uri(_url), do: :error

  defp loose_segments(nil), do: []

  defp loose_segments(path) do
    path
    |> String.split("/", trim: true)
    |> Enum.map(fn raw ->
      case decode(raw) do
        {:ok, segment} -> nfc(segment)
        :error -> raw
      end
    end)
  end

  # Nextcloud's and ownCloud's legacy endpoint is the user's own files
  # folder under another name, at the root or below a subdirectory install
  # (`/nextcloud/remote.php/webdav/...`). The username goes in as typed;
  # `Destination.possible_overlap?/2` compares it case-folded.
  defp canonical(segments, ""), do: segments
  defp canonical(segments, username), do: canonical(segments, username, [])

  defp canonical(["remote.php", "webdav" | rest], username, before),
    do: Enum.reverse(before, ["remote.php", "dav", "files", username | rest])

  defp canonical([segment | rest], username, before),
    do: canonical(rest, username, [segment | before])

  defp canonical([], _username, before), do: Enum.reverse(before)
end
