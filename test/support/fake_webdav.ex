defmodule KilnCMS.Test.FakeWebdav do
  @moduledoc """
  An in-memory WebDAV server behind the `Req.Test` stub a WebDAV backup
  destination sends to (`KilnCMS.Backups.Destination.Webdav`, #2222):
  folders and files, `PROPFIND` (`Depth` 0 and 1), `MKCOL`, `PUT`, `GET`,
  `DELETE` and `MOVE`, Basic auth, and failures injected per method.

  A server's answers differ by product, so `start/1` takes a `:profile`:

    * `:nextcloud` (default) — `d:` with Sabre's `s:`, `oc:` and `nc:`
      namespaces declared, a `404` propstat for a property a resource
      lacks, and percent-encoded absolute-path `href`s;
    * `:apache` — `mod_dav`: `D:`, with the properties under `lp1:` bound to
      `DAV:` and an `lp2:` of Apache's own;
    * `:nginx` — `dav-ext`: `D:`, and a `MKCOL` without a trailing `/`
      answers `409`;
    * `:default_ns` — `xmlns="DAV:"` and no prefix;
    * `:absolute_hrefs` — `href`s that are full URLs.

  Other options: `:username` and `:password` (Basic auth checked against
  them), `:dav_root` (a path; everything above it answers
  `:above_root`, `404` by default, to every method), `:host`.

  `inject/4` makes the next matching request of a method answer something
  else (see its doc). Every injected body carries `"SERVER-MESSAGE"`, which
  nothing of Kiln's may repeat.
  """

  import Plug.Conn

  @stub KilnCMS.Backups.Destination.Webdav

  @doc "Starts a server for the calling test and routes the stub to it. Answers its pid."
  @spec start(keyword()) :: pid()
  def start(opts \\ []) do
    dav_root = opts |> Keyword.get(:dav_root, "/") |> split()

    tree =
      dav_root
      |> prefixes()
      |> Map.new(&{&1, %{type: :collection, mtime: DateTime.utc_now()}})

    state = %{
      profile: Keyword.get(opts, :profile, :nextcloud),
      username: Keyword.get(opts, :username, "alice"),
      password: Keyword.get(opts, :password, "app-password-123"),
      dav_root: dav_root,
      above_root: Keyword.get(opts, :above_root, 404),
      host: Keyword.get(opts, :host, "dav.test"),
      # `false`: no `getcontentlength` for any file.
      sizes: Keyword.get(opts, :sizes, true),
      tree: tree,
      injections: [],
      log: []
    }

    pid = ExUnit.Callbacks.start_supervised!({Agent, fn -> state end}, id: make_ref())
    Req.Test.stub(@stub, fn conn -> handle(pid, conn) end)
    pid
  end

  @doc """
  The next request of `method` (`:propfind`, `:mkcol`, `:put`, `:get`,
  `:delete`, `:move`) answers `response` instead:

    * `{:status, status, headers}` — that status, a body with
      `SERVER-MESSAGE` in it, and `headers`;
    * `{:raw, status, body}` — that status and body;
    * `:drop` — the connection closes;
    * `{:transport, reason}` — the request fails with that transport error
      (a TLS alert, say);
    * `{:after, response}` — the request is done, then `response` answered;
    * `{:extra, xml}` — a `PROPFIND` answered as usual, with `xml` (more
      `response` elements) added; `xml` may be a function of the profile's
      element prefix (`"d:"`, `"D:"` or `""`).

  `opts`: `:times` (1, or `:infinity`), `:skip` (let this many matching
  requests through first), `:path` (only a request for this decoded
  path, `"/a/b"`, with no trailing `/`) and `:depth` (only one with this
  `Depth` header, `0` or `1`).
  """
  @spec inject(pid(), atom(), term(), keyword()) :: :ok
  def inject(pid, method, response, opts \\ []) do
    injection = %{
      method: method,
      response: response,
      times: Keyword.get(opts, :times, 1),
      skip: Keyword.get(opts, :skip, 0),
      path: opts |> Keyword.get(:path) |> then(&if(&1, do: split(&1))),
      depth: opts |> Keyword.get(:depth) |> then(&if(&1, do: to_string(&1)))
    }

    Agent.update(pid, &%{&1 | injections: &1.injections ++ [injection]})
  end

  @doc "Makes a folder (and its parents) directly."
  @spec mkdir(pid(), String.t()) :: :ok
  def mkdir(pid, path) do
    Agent.update(pid, fn state ->
      tree =
        path
        |> split()
        |> prefixes()
        |> Enum.reduce(state.tree, fn p, tree ->
          Map.put_new(tree, p, %{type: :collection, mtime: DateTime.utc_now()})
        end)

      %{state | tree: tree}
    end)
  end

  @doc "Writes a file directly (its folder made too), last modified at `mtime` (`nil`: unknown)."
  @spec put_file(pid(), String.t(), binary(), DateTime.t() | nil) :: :ok
  def put_file(pid, path, body, mtime \\ DateTime.utc_now()) do
    segments = split(path)
    mkdir(pid, "/" <> Enum.join(Enum.drop(segments, -1), "/"))

    Agent.update(pid, fn state ->
      %{state | tree: Map.put(state.tree, segments, %{type: :file, body: body, mtime: mtime})}
    end)
  end

  @doc "The file at `path`'s body, or `nil`."
  @spec file(pid(), String.t()) :: binary() | nil
  def file(pid, path) do
    case Agent.get(pid, &Map.get(&1.tree, split(path))) do
      %{type: :file, body: body} -> body
      _other -> nil
    end
  end

  @doc "Whether `path` is a folder."
  @spec dir?(pid(), String.t()) :: boolean()
  def dir?(pid, path),
    do: match?(%{type: :collection}, Agent.get(pid, &Map.get(&1.tree, split(path))))

  @doc "Every path, sorted, as `/a/b`."
  @spec paths(pid()) :: [String.t()]
  def paths(pid) do
    pid
    |> Agent.get(&Map.keys(&1.tree))
    |> Enum.map(&("/" <> Enum.join(&1, "/")))
    |> Enum.sort()
  end

  @doc """
  Every request so far, oldest first, as `%{method, path, slash?, headers,
  bytes}`: the decoded path as `/a/b`, whether the URL ended in `/`, the
  request headers (lowercase names) and the body's size.
  """
  @spec requests(pid()) :: [map()]
  def requests(pid), do: pid |> Agent.get(& &1.log) |> Enum.reverse()

  @doc "How many requests of `method` were made."
  @spec count(pid(), atom()) :: non_neg_integer()
  def count(pid, method), do: pid |> requests() |> Enum.count(&(&1.method == method))

  ## The plug

  @methods %{
    "PROPFIND" => :propfind,
    "MKCOL" => :mkcol,
    "PUT" => :put,
    "GET" => :get,
    "DELETE" => :delete,
    "MOVE" => :move
  }

  @doc false
  def handle(pid, conn) do
    {:ok, body, conn} = read_body(conn, length: 1_000_000_000)
    method = Map.get(@methods, conn.method, :other)
    # `path_info` keeps the percent-encoding; a server reads names decoded.
    segments = Enum.map(conn.path_info, &URI.decode/1)
    slash? = String.ends_with?(conn.request_path, "/")

    Agent.update(pid, fn state ->
      entry = %{
        method: method,
        host: conn.host,
        path: "/" <> Enum.join(segments, "/"),
        slash?: slash?,
        headers: Map.new(conn.req_headers),
        bytes: byte_size(body),
        body: body
      }

      %{state | log: [entry | state.log]}
    end)

    case take_injection(pid, method, segments, List.first(get_req_header(conn, "depth"))) do
      nil -> checked(pid, conn, method, segments, slash?, body)
      {:after, response} -> after_op(pid, conn, method, segments, slash?, body, response)
      {:extra, xml} -> checked(pid, assign(conn, :extra, xml), method, segments, slash?, body)
      response -> injected(conn, response)
    end
  end

  defp after_op(pid, conn, method, segments, slash?, body, response) do
    _done = checked(pid, conn, method, segments, slash?, body)
    injected(conn, response)
  end

  defp injected(conn, :drop), do: Req.Test.transport_error(conn, :closed)
  defp injected(conn, {:transport, reason}), do: Req.Test.transport_error(conn, reason)

  defp injected(conn, {:status, status, headers}) do
    conn
    |> then(&Enum.reduce(headers, &1, fn {k, v}, c -> put_resp_header(c, k, v) end))
    |> send_resp(status, "<p>SERVER-MESSAGE: refused, see https://evil.test</p>")
  end

  defp injected(conn, {:raw, status, body}), do: send_resp(conn, status, body)

  defp take_injection(pid, method, segments, depth) do
    Agent.get_and_update(pid, fn state ->
      case Enum.find_index(state.injections, &matches?(&1, method, segments, depth)) do
        nil -> {nil, state}
        index -> consume(state, index, Enum.at(state.injections, index))
      end
    end)
  end

  defp matches?(injection, method, segments, depth) do
    injection.method == method and injection.path in [nil, segments] and
      injection.depth in [nil, depth]
  end

  defp consume(state, index, %{skip: skip} = injection) when skip > 0,
    do: {nil, put_in_list(state, index, %{injection | skip: skip - 1})}

  defp consume(state, _index, %{times: :infinity, response: response}), do: {response, state}

  defp consume(state, index, %{times: times, response: response}) when times <= 1,
    do: {response, %{state | injections: List.delete_at(state.injections, index)}}

  defp consume(state, index, %{times: times, response: response} = injection),
    do: {response, put_in_list(state, index, %{injection | times: times - 1})}

  defp put_in_list(state, index, injection),
    do: %{state | injections: List.replace_at(state.injections, index, injection)}

  defp checked(pid, conn, method, segments, slash?, body) do
    state = Agent.get(pid, & &1)

    cond do
      not authorized?(conn, state) ->
        conn
        |> put_resp_header("www-authenticate", ~s(Basic realm="SERVER-MESSAGE"))
        |> send_resp(401, "SERVER-MESSAGE: bad login")

      not List.starts_with?(segments, state.dav_root) ->
        send_resp(conn, state.above_root, "SERVER-MESSAGE: outside the DAV root")

      true ->
        perform(pid, conn, method, segments, slash?, body)
    end
  end

  defp authorized?(conn, state) do
    expected = "Basic " <> Base.encode64(state.username <> ":" <> state.password)
    get_req_header(conn, "authorization") == [expected]
  end

  defp perform(pid, conn, :propfind, segments, _slash?, _body) do
    state = Agent.get(pid, & &1)
    depth = conn |> get_req_header("depth") |> List.first() || "infinity"

    case Map.get(state.tree, segments) do
      nil ->
        send_resp(conn, 404, "SERVER-MESSAGE: not found")

      node ->
        children = if depth == "1", do: children(state.tree, segments, node), else: []
        responses = Enum.map([{segments, node} | children], &response(state, &1))
        multistatus(conn, state.profile, [responses, extra(conn, state.profile)])
    end
  end

  defp perform(pid, conn, :mkcol, segments, slash?, _body) do
    state = Agent.get(pid, & &1)
    parent = Enum.drop(segments, -1)

    cond do
      state.profile == :nginx and not slash? ->
        send_resp(conn, 409, "SERVER-MESSAGE")

      Map.has_key?(state.tree, segments) ->
        send_resp(conn, 405, "SERVER-MESSAGE")

      not match?(%{type: :collection}, Map.get(state.tree, parent)) ->
        send_resp(conn, 409, "SERVER-MESSAGE")

      true ->
        update_tree(pid, &Map.put(&1, segments, %{type: :collection, mtime: DateTime.utc_now()}))
        send_resp(conn, 201, "")
    end
  end

  defp perform(pid, conn, :put, segments, _slash?, body) do
    state = Agent.get(pid, & &1)

    cond do
      not match?(%{type: :collection}, Map.get(state.tree, Enum.drop(segments, -1))) ->
        send_resp(conn, 409, "SERVER-MESSAGE")

      match?(%{type: :collection}, Map.get(state.tree, segments)) ->
        send_resp(conn, 405, "SERVER-MESSAGE")

      true ->
        existed? = Map.has_key?(state.tree, segments)

        update_tree(
          pid,
          &Map.put(&1, segments, %{type: :file, body: body, mtime: DateTime.utc_now()})
        )

        send_resp(conn, if(existed?, do: 204, else: 201), "")
    end
  end

  defp perform(pid, conn, :get, segments, _slash?, _body) do
    case Agent.get(pid, &Map.get(&1.tree, segments)) do
      %{type: :file, body: body} -> send_resp(conn, 200, body)
      %{type: :collection} -> send_resp(conn, 405, "SERVER-MESSAGE")
      nil -> send_resp(conn, 404, "SERVER-MESSAGE")
    end
  end

  defp perform(pid, conn, :delete, segments, _slash?, _body) do
    if Agent.get(pid, &Map.has_key?(&1.tree, segments)) do
      update_tree(pid, &Map.reject(&1, fn {path, _node} -> List.starts_with?(path, segments) end))
      send_resp(conn, 204, "")
    else
      send_resp(conn, 404, "SERVER-MESSAGE")
    end
  end

  defp perform(pid, conn, :move, segments, _slash?, _body) do
    state = Agent.get(pid, & &1)
    destination = conn |> get_req_header("destination") |> List.first()

    with %URI{host: host, path: path} when is_binary(path) <- URI.parse(destination || ""),
         true <- host == conn.host,
         %{type: :file} = node <- Map.get(state.tree, segments) do
      to = path |> String.split("/", trim: true) |> Enum.map(&URI.decode/1)
      move(pid, conn, state.tree, {segments, node}, to)
    else
      nil -> send_resp(conn, 404, "SERVER-MESSAGE")
      _bad_destination -> send_resp(conn, 502, "SERVER-MESSAGE: bad gateway")
    end
  end

  defp perform(_pid, conn, :other, _segments, _slash?, _body),
    do: send_resp(conn, 501, "SERVER-MESSAGE")

  defp move(pid, conn, tree, {from, node}, to) do
    existed? = Map.has_key?(tree, to)
    overwrite = conn |> get_req_header("overwrite") |> List.first() || "T"

    cond do
      not match?(%{type: :collection}, Map.get(tree, Enum.drop(to, -1))) ->
        send_resp(conn, 409, "SERVER-MESSAGE")

      existed? and overwrite == "F" ->
        send_resp(conn, 412, "SERVER-MESSAGE")

      true ->
        update_tree(pid, &(&1 |> Map.delete(from) |> Map.put(to, node)))
        send_resp(conn, if(existed?, do: 204, else: 201), "")
    end
  end

  defp children(tree, segments, %{type: :collection}) do
    depth = length(segments) + 1

    tree
    |> Enum.filter(fn {path, _child} ->
      length(path) == depth and List.starts_with?(path, segments)
    end)
    |> Enum.sort()
  end

  defp children(_tree, _segments, _file), do: []

  defp extra(conn, profile) do
    case conn.assigns[:extra] do
      fun when is_function(fun, 1) -> fun.(prefix(profile))
      xml -> xml || ""
    end
  end

  defp update_tree(pid, fun), do: Agent.update(pid, &%{&1 | tree: fun.(&1.tree)})

  ## Answers

  defp response(state, {path, node}) do
    href = href(state, path, node.type == :collection)
    p = prefix(state.profile)
    pp = prop_prefix(state.profile)

    modified =
      if node.mtime,
        do: "<#{pp}getlastmodified>#{http_date(node.mtime)}</#{pp}getlastmodified>",
        else: ""

    {found, missing} =
      case node.type do
        :collection ->
          {"<#{pp}resourcetype><#{p}collection/></#{pp}resourcetype>" <> modified,
           "<#{p}getcontentlength/>"}

        :file ->
          size = "<#{pp}getcontentlength>#{byte_size(node.body)}</#{pp}getcontentlength>"
          {"<#{pp}resourcetype/>" <> if(state.sizes, do: size, else: "") <> modified, ""}
      end

    missing =
      if state.profile == :nextcloud and missing != "",
        do:
          "<#{p}propstat><#{p}prop>#{missing}</#{p}prop>" <>
            "<#{p}status>HTTP/1.1 404 Not Found</#{p}status></#{p}propstat>",
        else: ""

    open =
      if state.profile == :apache,
        do: ~s(<#{p}response xmlns:lp1="DAV:" xmlns:lp2="http://apache.org/dav/props/">),
        else: "<#{p}response>"

    open <>
      "<#{p}href>#{href}</#{p}href>" <>
      "<#{p}propstat><#{p}prop>#{found}</#{p}prop>" <>
      "<#{p}status>HTTP/1.1 200 OK</#{p}status></#{p}propstat>" <>
      missing <> "</#{p}response>"
  end

  defp href(state, path, collection?) do
    encoded = Enum.map_join(path, &("/" <> URI.encode(&1, fn c -> URI.char_unreserved?(c) end)))
    encoded = if collection?, do: encoded <> "/", else: encoded
    encoded = if encoded == "", do: "/", else: encoded

    if state.profile == :absolute_hrefs, do: "https://#{state.host}" <> encoded, else: encoded
  end

  defp multistatus(conn, profile, responses) do
    p = prefix(profile)

    root =
      case profile do
        :nextcloud ->
          ~s(<d:multistatus xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns" ) <>
            ~s(xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">)

        :default_ns ->
          ~s(<multistatus xmlns="DAV:">)

        _d ->
          ~s(<D:multistatus xmlns:D="DAV:">)
      end

    body =
      IO.iodata_to_binary([
        ~s(<?xml version="1.0" encoding="utf-8"?>\n),
        root,
        responses,
        "</#{p}multistatus>"
      ])

    conn
    |> put_resp_content_type("application/xml")
    |> send_resp(207, body)
  end

  defp prefix(:nextcloud), do: "d:"
  defp prefix(:default_ns), do: ""
  defp prefix(_profile), do: "D:"

  defp prop_prefix(:apache), do: "lp1:"
  defp prop_prefix(profile), do: prefix(profile)

  @doc "A time as RFC 1123, as `getlastmodified` holds it."
  @spec http_date(DateTime.t()) :: String.t()
  def http_date(at), do: Calendar.strftime(at, "%a, %d %b %Y %H:%M:%S GMT")

  defp split(path), do: String.split(path, "/", trim: true)

  defp prefixes(segments), do: [[] | Enum.scan(segments, [], &(&2 ++ [&1]))]
end
