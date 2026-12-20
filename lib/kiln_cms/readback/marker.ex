defmodule KilnCMS.Readback.Marker do
  @moduledoc """
  The revision marker a consumer's page carries for a read-back check (#3951):

      <meta name="kiln-revision" content="<document id>@<updated_at>">
      <meta name="kiln-revision" content="<document id>@withdrawn">

  `updated_at` is the document's own, copied unchanged (ISO 8601) from whatever
  the page was rendered from. `withdrawn` is the explicit statement that the
  document has been taken down, for a site that keeps a page at the address.

  Pure parsing: what a marker means for a check is `KilnCMS.Readback.Judge`'s.
  """

  @name "kiln-revision"
  @withdrawn "withdrawn"

  @typedoc """
  One marker as found: whose it is and what it claims. `:malformed` is a tag
  with the right name whose value cannot be read; its document id is nil when
  even that part is unreadable.
  """
  @type t ::
          {Ecto.UUID.t(), DateTime.t()}
          | {Ecto.UUID.t(), :withdrawn}
          | {Ecto.UUID.t() | nil, :malformed}

  @doc "The `name` of the meta tag a page carries."
  @spec name() :: String.t()
  def name, do: @name

  @doc "The marker value for `document_id` at `revision` (or `:withdrawn`)."
  @spec value(Ecto.UUID.t(), DateTime.t() | :withdrawn) :: String.t()
  def value(document_id, :withdrawn), do: "#{document_id}@#{@withdrawn}"
  def value(document_id, %DateTime{} = at), do: "#{document_id}@#{DateTime.to_iso8601(at)}"

  @doc """
  Every marker in `html`, in document order. `[]` for a page without one, and
  for a body that is not readable HTML: both are "no marker", which never
  proves anything.
  """
  @spec extract(binary()) :: [t()]
  def extract(html) when is_binary(html) do
    case Floki.parse_document(html) do
      {:ok, tree} ->
        tree
        |> Floki.find(~s(meta[name="#{@name}"]))
        |> Enum.map(&(&1 |> content() |> parse()))

      {:error, _unreadable} ->
        []
    end
  rescue
    # The body is whatever the far end sent, so a parser crash on it is an
    # answer ("nothing readable here"), not a fault of the check.
    _unreadable -> []
  end

  # An absent `content` is a malformed marker, not an absent one.
  defp content(element), do: element |> Floki.attribute("content") |> List.first() || ""

  @doc "Read one marker value."
  @spec parse(String.t()) :: t()
  def parse(value) when is_binary(value) do
    case value |> String.trim() |> String.split("@", parts: 2) do
      [id, claim] -> claim(uuid(id), claim)
      [_no_separator] -> {nil, :malformed}
    end
  end

  defp claim(nil, _claim), do: {nil, :malformed}
  defp claim(id, @withdrawn), do: {id, :withdrawn}

  defp claim(id, claim) do
    case DateTime.from_iso8601(claim) do
      {:ok, at, _offset} -> {id, at}
      {:error, _reason} -> {id, :malformed}
    end
  end

  # The length first: `Ecto.UUID.cast/1` also takes a raw 16-byte binary.
  defp uuid(id) when byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp uuid(_id), do: nil
end
