defmodule KilnCMS.Backups.Destination.S3.Endpoint do
  @moduledoc """
  Where an S3 destination's requests go (#2221), and whether they may go
  there at all. A platform admin types the endpoint into a form, so it is
  treated like a webhook URL (`KilnCMS.Webhooks.SafeUrl`), with one opening
  the operator controls: `BACKUP_S3_PRIVATE_HOSTS`.

  `parse/2` checks the settings without contacting anything (the adapter's
  `validate/1`, and the start of every call):

    * the endpoint is an `https://` URL with a host and nothing else (no
      user info, path, query or fragment). `http://` only for a host
      `BACKUP_S3_PRIVATE_HOSTS` lists, whatever `SafeUrl`'s own HTTPS rule
      says;
    * an unlisted host is no `localhost`, `.local`, `.internal` or metadata
      name, and no private, loopback or link-local IP literal. A listed one
      (an exact, case-insensitive name) may be any of those but a metadata
      name or a link-local address, which no listing opens. The name that
      must be listed is the one connected to: `<bucket>.<host>` when the
      bucket is addressed virtual-hosted, so a private store needs either
      that name listed or `path_style` on;
    * the bucket follows S3's naming rules; one with a dot, or an endpoint
      that is an IP literal, is addressed path-style (a wildcard
      certificate covers no dotted bucket);
    * the region is lowercase letters, digits and `-` (`auto` for R2);
    * the prefix is `/`-separated segments of `A-Z a-z 0-9 . _ -`, none of
      them `.` or `..`, slashes at either end dropped.

  The host rules are `KilnCMS.Backups.Destination.HostPolicy`'s, shared
  with the other network adapters; the prefix rules are
  `KilnCMS.Backups.Destination.RemotePath`'s.

  `pin/1` resolves the host requests connect to (the bucket's own name when
  addressed virtual-hosted) and answers the one address to connect to:
  every address it resolves to must be allowed, as above. Run on save (a
  core validation) and before every call, so a name that resolves somewhere
  else by now is refused rather than followed. With DNS resolution off (the
  test env), a name pins to `nil` and is connected to by name.
  """

  alias KilnCMS.Backups.Destination.{HostPolicy, RemotePath}

  @enforce_keys [:scheme, :host, :port, :bucket, :region]
  defstruct [:scheme, :host, :port, :bucket, :region, prefix: [], path_style?: false]

  @type t :: %__MODULE__{
          scheme: String.t(),
          host: String.t(),
          port: pos_integer(),
          bucket: String.t(),
          region: String.t(),
          prefix: [String.t()],
          path_style?: boolean()
        }

  # How `HostPolicy` words this adapter's refusals (`docs/backups.md`
  # quotes them).
  @wording [env: "BACKUP_S3_PRIVATE_HOSTS", noun: "the endpoint"]

  @region ~r/\A[a-z0-9][a-z0-9-]{0,39}\z/
  @bucket ~r/\A[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]\z/

  @doc """
  The hosts `BACKUP_S3_PRIVATE_HOSTS` lists, lowercased: the only ones an S3
  destination may reach over `http://` or on a private or loopback address.
  """
  @spec private_hosts() :: [String.t()]
  def private_hosts, do: HostPolicy.private_hosts(KilnCMS.Backups.Destination.S3)

  @doc """
  Parses `BACKUP_S3_PRIVATE_HOSTS`: host names (or IP literals) separated by
  commas, trimmed and lowercased, blanks dropped. A name with a scheme, a
  port, a path or a wildcard is not a host name and is dropped, so the list
  only ever names exact hosts.
  """
  @spec parse_private_hosts(String.t() | nil) :: [String.t()]
  defdelegate parse_private_hosts(raw), to: HostPolicy

  @doc "The settings as an endpoint, or `{:error, message}`. See the moduledoc."
  @spec parse(map(), [String.t()]) :: {:ok, t()} | {:error, String.t()}
  def parse(settings, listed \\ private_hosts()) when is_map(settings) do
    with {:ok, uri} <- endpoint_uri(settings["endpoint"]),
         {:ok, bucket} <- bucket(settings["bucket"]),
         {:ok, region} <- region(settings["region"]),
         {:ok, prefix} <- prefix(settings["prefix"]) do
      host = uri.host |> String.downcase() |> String.trim_trailing(".")

      endpoint = %__MODULE__{
        scheme: uri.scheme,
        host: host,
        port: uri.port,
        bucket: bucket,
        region: region,
        prefix: prefix,
        path_style?:
          settings["path_style"] == true or String.contains?(bucket, ".") or ip_literal?(host)
      }

      # The name connected to is what must be listed: `bucket.host` when
      # virtual-hosted, so listing a host opens none of its subdomains.
      listed? = listed?(endpoint, listed)

      with :ok <- scheme(uri.scheme, listed?),
           :ok <- metadata(host),
           :ok <- HostPolicy.check_host(connect_host(endpoint), listed?, @wording),
           do: {:ok, endpoint}
    end
  end

  @doc """
  Whether `BACKUP_S3_PRIVATE_HOSTS` lists the exact name `endpoint`'s
  requests connect to (`connect_host/1`).
  """
  @spec listed?(t(), [String.t()]) :: boolean()
  def listed?(%__MODULE__{} = endpoint, listed \\ private_hosts()),
    do: connect_host(endpoint) in listed

  defp metadata(host) do
    if HostPolicy.metadata_name?(host),
      do: {:error, "the endpoint must not be a metadata host"},
      else: :ok
  end

  @doc "The host requests connect to: the bucket's own name, unless path-style."
  @spec connect_host(t()) :: String.t()
  def connect_host(%__MODULE__{path_style?: true, host: host}), do: host
  def connect_host(%__MODULE__{bucket: bucket, host: host}), do: bucket <> "." <> host

  @doc """
  The URL of `key` (a path under the bucket, `""` for the bucket itself)
  with `query`, already encoded. Keys and prefixes only ever hold characters
  that need no encoding (see the moduledoc and `object_key/3`).
  """
  @spec url(t(), String.t(), String.t()) :: String.t()
  def url(%__MODULE__{} = endpoint, key, query \\ "") do
    authority =
      case {endpoint.scheme, endpoint.port} do
        {"https", 443} -> url_host(connect_host(endpoint))
        {"http", 80} -> url_host(connect_host(endpoint))
        {_scheme, port} -> "#{url_host(connect_host(endpoint))}:#{port}"
      end

    path =
      if endpoint.path_style?,
        do: "/" <> Enum.join(Enum.reject([endpoint.bucket, key], &(&1 == "")), "/"),
        else: "/" <> key

    query = if query == "", do: "", else: "?" <> query
    "#{endpoint.scheme}://#{authority}#{path}#{query}"
  end

  defp url_host(host), do: if(String.contains?(host, ":"), do: "[#{host}]", else: host)

  @doc "The object key of `name` in `subdir` under the endpoint's prefix."
  @spec object_key(t(), String.t(), String.t()) :: String.t()
  def object_key(%__MODULE__{prefix: prefix}, subdir, name),
    do: Enum.join(prefix ++ [subdir, name], "/")

  @doc "The key prefix of `subdir` (or of everything, with `nil`), ending in `/`."
  @spec key_prefix(t(), String.t() | nil) :: String.t()
  def key_prefix(%__MODULE__{prefix: prefix}, nil),
    do: if(prefix == [], do: "", else: Enum.join(prefix, "/") <> "/")

  def key_prefix(%__MODULE__{prefix: prefix}, subdir),
    do: Enum.join(prefix ++ [subdir], "/") <> "/"

  @doc """
  The address to connect to for `endpoint`: `{:ok, address}`, `{:ok, nil}`
  when DNS resolution is off and the host is a name,
  `{:error, {:permanent, message}}` when any address it resolves to is not
  allowed, or `{:error, message}` when it doesn't resolve or the lookup
  times out. A call answers that last one as a transient error; saving a
  destination refuses it. See the moduledoc.
  """
  @spec pin(t(), [String.t()]) ::
          {:ok, :inet.ip_address() | nil} | {:error, String.t() | {:permanent, String.t()}}
  def pin(%__MODULE__{} = endpoint, listed \\ private_hosts()),
    do: HostPolicy.pin(connect_host(endpoint), listed?(endpoint, listed), @wording)

  @doc """
  Whether a destination may connect to `address`: never to a link-local or
  metadata address; to a private or loopback one only for a listed host.
  """
  @spec allowed_address?(:inet.ip_address(), boolean()) :: boolean()
  defdelegate allowed_address?(address, listed?), to: HostPolicy

  ## Settings

  defp endpoint_uri(raw) when is_binary(raw) do
    case URI.new(String.trim(raw)) do
      {:ok, %URI{host: host} = uri} when is_binary(host) and host != "" ->
        cond do
          uri.userinfo != nil -> {:error, "the endpoint must not contain credentials"}
          uri.query != nil or uri.fragment != nil -> {:error, "the endpoint must be a bare URL"}
          uri.path not in [nil, "", "/"] -> {:error, "the endpoint must not have a path"}
          true -> {:ok, uri}
        end

      _invalid ->
        {:error, "the endpoint must be a URL, e.g. https://s3.us-east-1.amazonaws.com"}
    end
  end

  defp endpoint_uri(_raw), do: {:error, "the endpoint is missing"}

  defp scheme("https", _listed?), do: :ok
  defp scheme("http", true), do: :ok

  defp scheme("http", false),
    do:
      {:error,
       "the endpoint must use https:// (http:// only for a host in BACKUP_S3_PRIVATE_HOSTS)"}

  defp scheme(_scheme, _listed?), do: {:error, "the endpoint must use https://"}

  defp ip_literal?(host), do: HostPolicy.ip_literal?(host)

  defp bucket(bucket) when is_binary(bucket) do
    bucket = String.trim(bucket)

    cond do
      not Regex.match?(@bucket, bucket) ->
        {:error,
         "the bucket name must be 3 to 63 lowercase letters, digits, dots and hyphens, " <>
           "starting and ending with a letter or digit"}

      String.contains?(bucket, ["..", ".-", "-."]) ->
        {:error, "the bucket name must not have two dots, or a dot next to a hyphen, in a row"}

      ip_literal?(bucket) ->
        {:error, "the bucket name must not look like an IP address"}

      String.starts_with?(bucket, "xn--") or String.ends_with?(bucket, "-s3alias") ->
        {:error, "the bucket name uses a prefix or suffix S3 reserves"}

      true ->
        {:ok, bucket}
    end
  end

  defp bucket(_bucket), do: {:error, "the bucket is missing"}

  defp region(region) when is_binary(region) do
    region = String.trim(region)

    if Regex.match?(@region, region),
      do: {:ok, region},
      else:
        {:error,
         "the region must be lowercase letters, digits and hyphens, e.g. us-east-1 or auto"}
  end

  defp region(_region), do: {:error, "the region is missing"}

  @doc """
  The prefix setting as segments (see the moduledoc), or `{:error, message}`.
  """
  @spec prefix(String.t() | nil) :: {:ok, [String.t()]} | {:error, String.t()}
  def prefix(prefix), do: RemotePath.segments(prefix, "the prefix")

  ## A bucket in the endpoint's host (#3141)

  # A region as AWS names one: us-east-1, eu-west-2, us-gov-west-1, cn-north-1.
  @aws_region "[a-z]{2}(?:-[a-z]+)+-[0-9]+"

  # The service hosts of the stores known to address a bucket as a name in
  # front of them (virtual-hosted style), each matched as a whole host. A
  # host in front of none of them names no bucket that can be told: a MinIO
  # or a NAS may be called anything, `s3` label or not.
  #
  # Each entry was checked against the provider's own documentation of its
  # virtual-hosted (`<bucket>.<service host>`) form (#3619); none was run
  # against a live store.
  @service_hosts [
    # AWS: s3, s3.<region>, s3.dualstack.<region>, s3-fips.<region>,
    # s3-fips.dualstack.<region>, the legacy s3-<region> and s3-external-1,
    # and Transfer Acceleration's s3-accelerate (dualstack or not).
    ~r/\As3(?:-fips)?(?:\.dualstack)?\.#{@aws_region}\.amazonaws\.com\z/,
    ~r/\As3-(?:#{@aws_region}|external-1)\.amazonaws\.com\z/,
    ~r/\As3(?:-accelerate(?:\.dualstack)?)?\.amazonaws\.com\z/,
    # AWS in China (Beijing, Ningxia): s3.<region> and s3.dualstack.<region>
    # under amazonaws.com.cn. No global host, FIPS or Transfer Acceleration
    # there.
    ~r/\As3(?:\.dualstack)?\.cn-[a-z]+-[0-9]+\.amazonaws\.com\.cn\z/,
    # Backblaze B2: s3.<region>.backblazeb2.com.
    ~r/\As3\.[a-z0-9-]+\.backblazeb2\.com\z/,
    # Wasabi: s3.wasabisys.com and s3.<region>.wasabisys.com.
    ~r/\As3(?:\.[a-z0-9-]+)?\.wasabisys\.com\z/,
    # Scaleway: s3.<region>.scw.cloud.
    ~r/\As3\.[a-z0-9-]+\.scw\.cloud\z/,
    # OVHcloud: s3.<region>.io.cloud.ovh.net and s3.<region>.perf.cloud.ovh.net.
    ~r/\As3\.[a-z0-9-]+\.(?:io|perf)\.cloud\.ovh\.net\z/,
    # Akamai (Linode): <cluster>.linodeobjects.com, e.g. us-ord-1.
    ~r/\A[a-z]{2}-[a-z]+-[0-9]+\.linodeobjects\.com\z/,
    # DigitalOcean Spaces: <region>.digitaloceanspaces.com, e.g. nyc3 (and
    # not the cdn host, which serves no S3 API).
    ~r/\A[a-z]+[0-9]+\.digitaloceanspaces\.com\z/,
    # Google Cloud Storage's XML API.
    ~r/\Astorage\.googleapis\.com\z/,
    # Cloudflare R2: <account id>.r2.cloudflarestorage.com, and in front of
    # a jurisdiction (eu, fedramp, us) under it.
    ~r/\A[0-9a-f]{32}(?:\.(?:eu|fedramp|us))?\.r2\.cloudflarestorage\.com\z/
  ]

  @doc """
  Whether `host` (an endpoint's, lowercased) is a bucket's own name on a
  known store: `{:ok, bucket, service_host}` when it is `<bucket>.<service
  host>` for one of the service hosts above, `:none` otherwise. The bucket
  is everything in front of the shortest service host that matches, dots
  and all, as the store reads it. A host of no known store is never one
  (`:none`), whatever its labels: a MinIO may be called `s3.nas.home.arpa`.

  An endpoint that is such a host addresses its bucket through the host,
  not the bucket setting: path-style, it writes into `<bucket>` under a
  key starting with the bucket setting; virtual-hosted, into
  `<bucket setting>.<bucket>`. A new destination with one is refused
  (`KilnCMS.Backups.DestinationConfig.Validations.AdapterSettings`), and
  `KilnCMS.Backups.Destination.overlap?/2` reads a stored one both ways.
  """
  @spec bucket_in_host(String.t()) :: {:ok, String.t(), String.t()} | :none
  def bucket_in_host(host) when is_binary(host) do
    labels = String.split(host, ".")

    # The bucket is never empty, so it has at least one label: try the
    # shortest service host first, the longest bucket.
    (length(labels) - 1)..1//-1
    |> Enum.find_value(:none, fn at ->
      {bucket, service} = Enum.split(labels, at)
      service = Enum.join(service, ".")

      if "" not in bucket and Enum.any?(@service_hosts, &Regex.match?(&1, service)),
        do: {:ok, Enum.join(bucket, "."), service}
    end)
  end

  def bucket_in_host(_host), do: :none
end
