defmodule KilnCMS.Backups.Redact do
  @moduledoc """
  The one place backup text is scrubbed of credentials (#2217).

  Everything a backup run writes down for people to read — a `Run`'s error and
  log, an rclone destination's display key, rclone's stderr, values taken from a
  cron manifest — goes through `text/2`. A single path means a new place that
  records text cannot quietly skip one of the passes.

  Three passes, in order of reliability:

    1. **Known secrets**, removed literally (`env`, plus the well-known secret
       variables of this process). Catches a password with characters the
       patterns below cannot match. Secrets shorter than #{6} characters are
       skipped: a short one appears inside ordinary words, and blanking every
       occurrence turns `pg_dump: error` into `***g_dum***: error`. The
       TLS settings a backup passes (`PGSSLMODE`, `PGSSLROOTCERT`) are not
       secrets and are left alone.
    2. **URL userinfo** — `scheme://user:pass@host` becomes `scheme://***@host`.
    3. **`key=value` credentials** — `password=…`, `secret_access_key=…`,
       `token=…`, including the rclone connection-string remotes
       (`:s3,access_key_id=…,secret_access_key=…:bucket`, a valid
       `BACKUP_RCLONE_REMOTE`). A quoted value is consumed whole; an unquoted
       one runs to the next whitespace, comma, `&`, `;` or `:`.

  An Elixir term goes through `term/2`, which first blanks its credentials in
  the term itself, whatever their type, and then runs the passes above.

  Redaction errs towards removing too much, never too little.
  """

  @min_literal_secret 6

  # Names of variables whose values are secrets whenever they are set.
  @secret_env ~w(PGPASSWORD RCLONE_CONFIG_PASS AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN)

  # Names of variables a command is run with whose values are NOT secrets, and
  # appear in the very errors that explain a failure: blanking `require` (the
  # PGSSLMODE a backup sets, #2830) turns "SSL was required" into "SSL was
  # ***d". By name only, never by value.
  @public_env ~w(PGSSLMODE PGSSLROOTCERT)

  # A key containing one of these words carries a credential.
  @key_words "pass|pwd|secret|token|key|auth|credential|signature"
  @key_value Regex.compile!(
               ~S{(?<![A-Za-z0-9_.-])([A-Za-z0-9_.-]*(?:} <>
                 @key_words <>
                 ~S{)[A-Za-z0-9_.-]*)=(?:'[^']*'|"[^"]*"|[^\s,&;:'"]+)},
               "i"
             )
  @userinfo ~r{([a-z][a-z0-9+.-]*://)[^@\s/]+@}i

  # An `inspect/2`ed term's credential pairs (#3842): `password: "…"`,
  # `"api_key" => "…"`, `token: ~c"…"`. The key words are the same; the
  # value is a quoted string or charlist (escapes included).
  @term_pair Regex.compile!(
               ~S{((?<![A-Za-z0-9_])[A-Za-z0-9_]*(?:} <>
                 @key_words <>
                 ~S{)[A-Za-z0-9_]*:\s+|"[^"]*(?:} <>
                 @key_words <>
                 ~S{)[^"]*"\s+=>\s+)(~c)?"(?:[^"\\]|\\.)*"},
               "i"
             )
  # Inside an inspected string a quoted value's quotes are escaped:
  # `pass=\"…\"`, which `@key_value` reads as ending at the backslash.
  @escaped_key_value Regex.compile!(
                       ~S{(?<![A-Za-z0-9_.-])([A-Za-z0-9_.-]*(?:} <>
                         @key_words <>
                         ~S{)[A-Za-z0-9_.-]*)=\\"(?:(?!\\").)*\\"},
                       "i"
                     )

  @doc """
  `text` with credentials replaced by `***`.

  `env` is the `[{var, secret}]` list of the environment a command was run
  with. A non-binary `text` is returned as `""`.
  """
  @spec text(term(), [{String.t(), String.t()}]) :: String.t()
  def text(text, env \\ [])

  def text(text, env) when is_binary(text) do
    (env_secrets(env) ++ process_secrets())
    |> Enum.uniq()
    |> Enum.reduce(text, &String.replace(&2, &1, "***"))
    |> String.replace(@userinfo, "\\1***@")
    # `\\1`, NOT `\\g{name}`: `Regex.replace/4` supports numbered groups only,
    # and a named reference makes it raise on exactly the input this scrubs.
    |> String.replace(@key_value, "\\1=***")
  end

  def text(_other, _env), do: ""

  @doc """
  `text/2`, then cut to `max` characters. The cut comes after redaction, so a
  secret straddling the boundary cannot survive as a fragment.
  """
  @spec text(term(), [{String.t(), String.t()}], pos_integer()) :: String.t()
  def text(text, env, max) when is_integer(max) and is_binary(text) do
    # Bound the work first: a cron manifest's text is untrusted and unbounded,
    # and the key=value pattern is quadratic on a long keyword-dense run. The
    # bound is generous (8x the result) so a secret is not cut mid-way in any
    # realistic message; the final cut still comes after redaction.
    text |> String.slice(0, max * 8) |> text(env) |> String.slice(0, max)
  end

  def text(_other, _env, max) when is_integer(max), do: ""

  # `term/2`'s walk: `inspect/2` shows 20 items and 500 characters, so what
  # is past these is never shown.
  @max_items 30
  @max_depth 12
  @max_chars 4_000

  @key_word Regex.compile!(@key_words <> "|userinfo", "i")

  @doc """
  `term` as text for an operator's log line that shows a reason no sentence
  knows (`KilnCMS.Backups.Before.describe_for_operator/1`), cut to `max`
  characters. Redacted in the term, before it is `inspect/2`ed (#3852):

    * a value under a credential's name (a map or struct key, the first
      element of a tuple such as a keyword pair) is `"***"` whatever its
      type: a binary that prints as `<<…>>`, `{:system, "VAR"}`, a number,
      a function, a list. `nil` and booleans stay;
    * every other string or charlist goes through `text/2`, before
      `inspect/2` can cut a URL short of the `@` that marks its password;
    * the element after a command's credential option in a list
      (`["--password", "…"]`) is `"***"`;
    * a binary that isn't printable is `"*** (N bytes)"`: its bytes could
      be read back into the text the patterns look for.

  Then `inspect/2` (bounded: `limit: 20`, `printable_limit: 500`), the
  credential pairs of Elixir's own syntax (`password: "…"`, `"token" =>
  "…"`) and `text/3` over the result, as a second net.
  """
  @spec term(term(), pos_integer()) :: String.t()
  def term(term, max) when is_integer(max) do
    term
    |> scrub(@max_depth)
    |> inspect(limit: 20, printable_limit: 500)
    # Bounded before the passes, as `text/3` does: a deep term can still
    # inspect long, and the patterns are super-linear on dense input.
    |> String.slice(0, max * 8)
    |> String.replace(@term_pair, "\\1\"***\"")
    |> String.replace(@escaped_key_value, "\\1=***")
    |> text([], max)
  end

  # First, so a list's end is `[]` at any depth (`scrub_list/3`).
  defp scrub([], _depth), do: []
  defp scrub(_term, 0), do: :...

  defp scrub(text, _depth) when is_binary(text) do
    if String.printable?(text),
      do: text(text, [], @max_chars),
      else: "*** (#{byte_size(text)} bytes)"
  end

  defp scrub(bits, _depth) when is_bitstring(bits), do: "*** (#{bit_size(bits)} bits)"

  # Its fields only, put back in the struct, so it still inspects as itself.
  defp scrub(%module{} = struct, depth) do
    struct
    |> Map.from_struct()
    |> Map.new(fn {field, value} -> {field, scrub_value(field, value, depth - 1)} end)
    |> Map.put(:__struct__, module)
  end

  defp scrub(map, depth) when is_map(map) do
    map
    |> Enum.take(@max_items)
    |> Map.new(fn {key, value} ->
      {scrub(key, depth - 1), scrub_value(key, value, depth - 1)}
    end)
  end

  defp scrub({}, _depth), do: {}

  defp scrub(tuple, depth) when is_tuple(tuple) do
    [first | rest] = Tuple.to_list(tuple)

    List.to_tuple([
      scrub(first, depth - 1) | Enum.map(rest, &scrub_value(first, &1, depth - 1))
    ])
  end

  defp scrub(list, depth) when is_list(list) do
    case charlist(list, @max_chars) do
      [] -> unicode(list) || scrub_list(list, depth, @max_items)
      chars -> chars |> List.to_string() |> text([], @max_chars) |> String.to_charlist()
    end
  end

  defp scrub(other, _depth), do: other

  # Element by element: the list can be improper. What follows a command's
  # credential option (`["--password", "…"]`) is its value.
  defp scrub_list([<<"-", _::binary>> = option, value | tail], depth, left) when left > 0 do
    if credential?(option) and not String.contains?(option, "="),
      do: [scrub(option, depth - 1), "***" | scrub_list(tail, depth, max(left - 2, 0))],
      else: [scrub(option, depth - 1) | scrub_list([value | tail], depth, left - 1)]
  end

  defp scrub_list([head | tail], depth, left) when left > 0,
    do: [scrub(head, depth - 1) | scrub_list(tail, depth, left - 1)]

  defp scrub_list([_ | _], _depth, _none_left), do: []

  # The end of the list: `[]`, or an improper list's last value.
  defp scrub_list(tail, depth, _left), do: scrub(tail, depth - 1)

  # A charlist with a character past ASCII, which `inspect/2` prints as
  # numbers: redacted text when a pattern finds a credential in it, else
  # `nil` (a list of numbers can look like one).
  defp unicode(list) do
    with [_ | _] = chars <- characters(list, @max_chars),
         text = List.to_string(chars),
         redacted when redacted != text <- text(text, [], @max_chars) do
      redacted
    else
      _nothing_found -> nil
    end
  end

  defp characters([char | rest], left)
       when left > 0 and (char in 9..0xD7FF or char in 0xE000..0x10FFFF),
       do: [char | characters(rest, left - 1)]

  defp characters(_rest, _left), do: []

  # `list`'s first characters when `inspect/2` would print it as a charlist
  # (it looks at the first 500), else `[]`.
  defp charlist(list, max) do
    if List.ascii_printable?(list, 500), do: ascii(list, max), else: []
  end

  defp ascii([char | rest], left) when left > 0 and char in 0..127,
    do: [char | ascii(rest, left - 1)]

  defp ascii(_rest, _left), do: []

  defp scrub_value(key, value, depth) do
    if credential?(key) and value not in [nil, true, false],
      do: "***",
      else: scrub(value, depth)
  end

  defp credential?(key) when is_atom(key), do: credential?(Atom.to_string(key))

  defp credential?(key) when is_binary(key),
    do: String.printable?(key) and Regex.match?(@key_word, String.slice(key, 0, 200))

  defp credential?([_ | _] = key) do
    case charlist(key, 200) do
      [] -> false
      chars -> chars |> List.to_string() |> credential?()
    end
  end

  defp credential?(_key), do: false

  defp env_secrets(env) do
    for {var, secret} <- env,
        var not in @public_env,
        is_binary(secret),
        String.length(secret) >= @min_literal_secret,
        do: secret
  end

  defp process_secrets do
    for var <- @secret_env,
        secret = System.get_env(var),
        String.length(secret) >= @min_literal_secret,
        do: secret
  end
end
