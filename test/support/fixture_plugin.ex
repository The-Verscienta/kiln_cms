defmodule KilnCMS.FixturePlugin.CalloutBlock do
  @moduledoc """
  A plugin-contributed block type (test fixture, D18): exercises the whole
  block pipeline — storage union membership, editor palette, firing render,
  search projection — without a single core edit.
  """
  use Kiln.Block

  block :callout do
    field :text, :string, required: true
    field :tone, :string, default: "info"
  end

  # Plain-var heads (never `%__MODULE__{}` — the struct is built at
  # @before_compile, so matching it breaks clean compiles).
  @impl Kiln.Block.Renderer
  def render(block, :web),
    do: [
      ~s(<aside class="callout callout-),
      esc(block.tone || "info"),
      ~s(">),
      esc(block.text || ""),
      "</aside>"
    ]

  def render(block, :json),
    do: %{"_type" => "callout", "text" => block.text, "tone" => block.tone}

  def render(_block, _surface), do: nil

  @impl Kiln.Block.Renderer
  def search_text(block), do: block.text || ""

  defp esc(value), do: value |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end

defmodule KilnCMS.FixturePlugin.RestrictedRequiredBlock do
  @moduledoc """
  A plugin-contributed block type (test fixture): combines `required: true`
  with `editable_by:` on the same field — a combination no CORE block
  currently uses (code-review finding #7 on PR #1250, following #935).
  `KilnCMS.CMS.ContentCopyTest` exercises the duplicate/translate path this is
  for; nothing else in the suite should notice this block exists.
  """
  use Kiln.Block

  block :restricted_required do
    field :locked_text, :string, required: true, editable_by: [:admin]
  end

  @impl Kiln.Block.Renderer
  def render(block, :json),
    do: %{"_type" => "restricted_required", "locked_text" => block.locked_text}

  def render(_block, _surface), do: nil

  @impl Kiln.Block.Renderer
  def search_text(block), do: block.locked_text || ""
end

defmodule KilnCMS.FixturePlugin.RestrictedRequiredDefaultBlock do
  @moduledoc """
  A plugin-contributed block type (test fixture): combines `required: true`,
  `editable_by:`, AND `default:` on the same field — the DSL allows
  `allow_nil?: false` and a `default:` together, so a required + restricted
  field CAN be reset to its declared default rather than forcing the whole
  block to be dropped (code-review finding #2 on the review following PR
  #1250/#935). `RestrictedRequiredBlock` (no default) is the case where a drop
  is the only option; this is the case where it is not.
  """
  use Kiln.Block

  block :restricted_required_default do
    field :locked_text, :string, required: true, editable_by: [:admin], default: "redacted"
  end

  @impl Kiln.Block.Renderer
  def render(block, :json),
    do: %{"_type" => "restricted_required_default", "locked_text" => block.locked_text}

  def render(_block, _surface), do: nil

  @impl Kiln.Block.Renderer
  def search_text(block), do: block.locked_text || ""
end

defmodule KilnCMS.FixturePlugin.ChecklistBlock do
  @moduledoc """
  A plugin-contributed block type (test fixture) with a table-like
  `{:array, :map}` field declared through `item_keys:`, and the optional
  editor metadata (`label/0`, `icon/0`, `description/0`). Exercises the
  content editor's declared-row editor and palette copy for plugin blocks,
  which before these seams showed no input for the rows at all and listed the
  block as its raw name with the generic icon and description.
  """
  use Kiln.Block

  block :checklist do
    field :title, :string, description: "Shown above the list."
    # `task` is prose a translator (and the visual-editing bridge, #3384) sees;
    # `owner` names a person, so it isn't.
    field :items, {:array, :map}, default: [], item_keys: [:task, :owner], translatable: [:task]
  end

  @impl Kiln.Block.Renderer
  def render(block, :web) do
    items =
      for item <- List.wrap(block.items),
          is_map(item),
          do: ["<li>", esc(item["task"] || ""), "</li>"]

    [~s(<ul class="checklist">), items, "</ul>"]
  end

  def render(block, :json),
    do: %{"_type" => "checklist", "title" => block.title, "items" => block.items}

  def render(_block, _surface), do: nil

  @impl Kiln.Block.Renderer
  def search_text(block),
    do: block.items |> List.wrap() |> Enum.map_join(" ", &(&1["task"] || ""))

  @impl Kiln.Block.Renderer
  def label, do: "Checklist"

  @impl Kiln.Block.Renderer
  def icon, do: "hero-check-circle"

  @impl Kiln.Block.Renderer
  def description, do: "Tasks with an owner each"

  defp esc(value), do: value |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end

defmodule KilnCMS.FixturePlugin.NoteBlock do
  @moduledoc """
  A plugin-contributed block type (test fixture) with a `:rich_text` field
  (#2768): a plugin's Portable Text gets the same write check, repair and
  link scrub as a core `rich_text` body.
  """
  use Kiln.Block

  block :note do
    field :title, :string
    field :summary, :rich_text, default: []
  end

  @impl Kiln.Block.Renderer
  def render(block, :web),
    do: [~s(<aside class="note">), KilnCMS.Blocks.PortableText.to_html(block.summary), "</aside>"]

  def render(block, :json),
    do: %{"_type" => "note", "title" => block.title, "summary" => block.summary}

  def render(_block, _surface), do: nil

  @impl Kiln.Block.Renderer
  def search_text(block), do: KilnCMS.Blocks.PortableText.to_plain_text(block.summary)
end

defmodule KilnCMS.FixturePlugin.ProductCardBlock do
  @moduledoc """
  A plugin-contributed block type (test fixture) that opts fields into
  field-level localization (#1327): the image and price are one value for the
  whole document (`localized: :shared`), the caption falls back along the
  site's locale chain when a variant leaves it empty (`localized: :fallback`),
  and the name stays per locale, as every field always was. `in_stock` is a
  shared boolean.
  """
  use Kiln.Block

  block :product_card do
    field :name, :string
    field :image_url, :string, translatable: false, localized: :shared
    field :price, :integer, localized: :shared
    field :caption, :string, localized: :fallback
    # A shared boolean: the editor's checkbox ignores `readonly`, so it is
    # the case that has to be disabled on a translation instead (#1860).
    field :in_stock, :boolean, localized: :shared
  end

  @impl Kiln.Block.Renderer
  def render(block, :web),
    do: [
      ~s(<figure class="product-card"><figcaption>),
      esc(block.name || ""),
      " — ",
      esc(block.caption || ""),
      "</figcaption></figure>"
    ]

  def render(block, :json),
    do: %{
      "_type" => "product_card",
      "name" => block.name,
      "image_url" => block.image_url,
      "price" => block.price,
      "caption" => block.caption
    }

  def render(_block, _surface), do: nil

  @impl Kiln.Block.Renderer
  def search_text(block),
    do: [block.name, block.caption] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" ")

  defp esc(value), do: value |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Rating do
  @moduledoc """
  A plugin-contributed custom field type (test fixture, D18): a 1–5 star
  rating. Exercises the field-type registry end to end — the fields admin
  offers it, `ApplyCustomFields` dispatches writes to `cast/2`, and the
  content editor renders a number input with the declared min/max. It also
  offers a choice of editor input (`c:Kiln.FieldType.widgets/1`, #2284).
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def description, do: "One to five stars. For a review score."

  @impl Kiln.FieldType
  def cast(value, _definition) do
    case value do
      n when is_integer(n) and n in 1..5 -> {:ok, n}
      other -> parse(other)
    end
  end

  defp parse(value) do
    case Integer.parse(to_string(value)) do
      {n, ""} when n in 1..5 -> {:ok, n}
      _ -> {:error, "must be a rating from 1 to 5"}
    end
  end

  @impl Kiln.FieldType
  def input_type, do: "number"

  # A choice of editor input (#2284): the plain number box (the default) or
  # stars. Only the stars widget changes the markup, so a field that never
  # picked one renders exactly as before the type offered a choice.
  @impl Kiln.FieldType
  def widgets(_definition), do: [:number, {:stars, "Stars"}]

  @impl Kiln.FieldType
  def input_attrs(definition) do
    case Kiln.FieldType.widget(definition, __MODULE__) do
      "stars" -> %{min: 1, max: 5, "data-widget": "stars"}
      _number -> %{min: 1, max: 5}
    end
  end

  @doc """
  A word form of the rating, for slug/alias patterns (#804).

  The generic `[field:<name>]` token already gives `3`. This is the thing the
  generic path cannot produce — a value derived from the stored one — and it is
  scoped to *this field's* name, so two rating fields on one type each get their
  own token rather than fighting over a shared one.
  """
  @impl Kiln.FieldType
  def tokens(definition) do
    [
      %{
        match: ~r/\Afield:#{Regex.escape(definition.name)}\.word\z/,
        resolve: fn _token, context ->
          context
          |> Map.get(:custom_fields, %{})
          |> Kernel.||(%{})
          |> Map.get(definition.name)
          |> word()
        end
      }
    ]
  end

  @words %{1 => "one", 2 => "two", 3 => "three", 4 => "four", 5 => "five"}

  defp word(value) when is_integer(value), do: Map.get(@words, value, "")

  defp word(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> word(n)
      _other -> ""
    end
  end

  defp word(_value), do: ""
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Tokenless do
  @moduledoc """
  A plugin field type that implements the behaviour but NOT the optional
  `c:Kiln.FieldType.tokens/1` (test fixture).

  Exists so `KilnCMS.CMS.Slugs.type_token_definitions/1`'s
  `Code.ensure_loaded?/1 and function_exported?/3` probe has a case that
  actually reaches it. A CORE field type cannot: `FieldTypes.get/1` returns
  `nil` for those, so a `:text` field exercises the nil clause and never the
  probe — which is why the branch shipped uncovered.
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def cast(value, _definition), do: {:ok, to_string(value)}
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Exploding do
  @moduledoc """
  A plugin field type whose `c:Kiln.FieldType.tokens/1` raises (test fixture),
  and whose `c:Kiln.FieldType.graphql_kind/1` raises for a field named
  `kaboom…` (#3412).

  A third party's token list must never be able to fail the save it was merely
  decorating, so `type_token_definitions/1` rescues. This is the case that
  proves the rescue is still there.

  A test that needs a broken or a changing `cast/2` puts a function under
  `cast_key/0` in its own process, which casts itself or is a caller of the one
  that does (#3881).
  """
  use Kiln.FieldType

  @doc "The process dictionary key of a `cast/1` to use instead."
  def cast_key, do: {__MODULE__, :cast}

  @impl Kiln.FieldType
  def cast(value, _definition) do
    case Enum.find_value([self() | Process.get(:"$callers", [])], &cast_of/1) do
      nil -> {:ok, to_string(value)}
      cast -> cast.(value)
    end
  end

  defp cast_of(pid) when pid == self(), do: Process.get(cast_key())

  defp cast_of(pid) do
    with {:dictionary, held} <- Process.info(pid, :dictionary),
         {_key, cast} <- List.keyfind(held, cast_key(), 0),
         do: cast,
         else: (_none -> nil)
  end

  @impl Kiln.FieldType
  def tokens(_definition), do: raise("plugin token list blew up")

  # Raises only for a field named `kaboom…` (#3412) and throws for one named
  # `kathrow…` (#3884), so the host's guard has a case and every other path
  # keeps the default `:json` kind.
  @impl Kiln.FieldType
  def graphql_kind(%{name: "kaboom" <> _rest}), do: raise("plugin graphql_kind blew up")
  def graphql_kind(%{name: "kathrow" <> _rest}), do: throw(:plugin_graphql_kind_threw)
  def graphql_kind(_definition), do: :json
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Lookup do
  @moduledoc """
  A plugin field type with a client hook and a server callback (test fixture,
  #1918): `c:Kiln.FieldType.input_hook/1` names a colocated hook declared
  below, and `c:Kiln.FieldType.handle_input_event/3` answers it. Its events
  cover every outcome the editor has to relay: a reply, an error, a raise, a
  malformed return, and a slow call a newer event supersedes.
  """
  use Kiln.FieldType
  # Not just `import Phoenix.Component`: LiveView collects colocated hooks
  # only from modules that `use` it.
  use Phoenix.Component

  @impl Kiln.FieldType
  def cast(value, _definition), do: {:ok, to_string(value)}

  # A field named `explode_hook` raises here, so the editor's rescue (render
  # the plain input, drop the hook) has a case to prove it on. The doctor's
  # probe definition is named otherwise and sees the real hook.
  @impl Kiln.FieldType
  def input_hook(%{name: "explode_hook"}), do: raise("plugin hook blew up")

  def input_hook(_definition),
    do: %{hook: Kiln.FieldType.colocated_hook(__MODULE__, "Suggest"), data: %{min_chars: 3}}

  @impl Kiln.FieldType
  def handle_input_event("suggest", %{"q" => q}, %{definition: definition}),
    do: {:ok, %{suggestions: ["#{q} Street"], field: definition.name}}

  def handle_input_event("nothing", _params, _context), do: {:error, "no match"}
  def handle_input_event("boom", _params, _context), do: raise("lookup blew up")
  def handle_input_event("odd", _params, _context), do: :not_a_reply

  # Tells a test it has started (via a registered name, so the client payload
  # carries nothing process-shaped), then never returns.
  def handle_input_event("slow", _params, _context) do
    if probe = Process.whereis(:lookup_fixture_slow), do: send(probe, {:slow_started, self()})
    Process.sleep(:infinity)
  end

  # Never rendered: compiling it is what bundles the hook (see Kiln.FieldType,
  # "Client hooks").
  @doc false
  def __hooks__(assigns) do
    ~H"""
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Suggest">
      export default {
        mounted() {
          this.ref = 0
          this.handleEvent("kiln:field_reply", ({field, ref, reply}) => {
            if (field !== this.el.dataset.field || ref !== this.ref) return
            this.el.dataset.suggestions = JSON.stringify(reply?.suggestions || [])
          })
          this.el.addEventListener("input", (e) => {
            this.pushEvent("kiln:field_event", {
              field: this.el.dataset.field, event: "suggest",
              params: {q: e.target.value}, ref: ++this.ref
            })
          })
        }
      }
    </script>
    """
  end
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Tag do
  @moduledoc """
  A plugin field type that takes lists and drops repeats (test fixture,
  #2680): a short tag, trimmed and lowercased, at most 40 characters. Typed
  for GraphQL as a string, and described by its own `json_schema/1`.

  It borrows `Lookup`'s client hook, so a list field of a hooked type has a
  case to prove the hook is left off its item inputs.
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def multiple?, do: true

  @impl Kiln.FieldType
  def unique_items?, do: true

  @impl Kiln.FieldType
  def graphql_kind(_definition), do: :string

  @impl Kiln.FieldType
  def json_schema(_definition), do: %{"type" => "string", "maxLength" => 40}

  @impl Kiln.FieldType
  def input_hook(_definition),
    do: %{hook: Kiln.FieldType.colocated_hook(KilnCMS.FixturePlugin.FieldTypes.Lookup, "Suggest")}

  @impl Kiln.FieldType
  def cast(value, _definition) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" ->
        {:error, "must not be blank"}

      tag ->
        if String.length(tag) > 40,
          do: {:error, "must be at most 40 characters"},
          else: {:ok, tag}
    end
  end

  def cast(_value, _definition), do: {:error, "must be a tag"}
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Shapeshifter do
  @moduledoc """
  A plugin field type that takes lists but whose `cast/2` answers a map for
  a value starting with `{` (test fixture, #2680): the case that proves the
  write path refuses a list item that is not one string or number, rather
  than storing it. Its `json_schema/1` is an `anyOf` with a `null` member,
  for the schema export's item normaliser. Its `graphql_kind/1` raises for a
  field named `kaboom…` (#3884): a list whose kind cannot be told. Its `cast/2`
  raises for `!raise`, throws for `!throw` and breaks its contract for
  `!contract`.
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def multiple?, do: true

  @impl Kiln.FieldType
  def json_schema(_definition),
    do: %{"anyOf" => [%{"type" => "string"}, %{"type" => "object"}, %{"type" => "null"}]}

  @impl Kiln.FieldType
  def graphql_kind(%{name: "kaboom" <> _rest}), do: raise("plugin graphql_kind blew up")
  def graphql_kind(_definition), do: :json

  @impl Kiln.FieldType
  def cast("{" <> _rest = value, _definition), do: {:ok, %{"raw" => value}}
  def cast("!raise", _definition), do: raise("plugin cast blew up")
  def cast("!throw", _definition), do: throw(:plugin_cast)
  def cast("!contract", _definition), do: :not_a_cast
  def cast(value, _definition), do: {:ok, value |> to_string() |> String.trim()}
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Score do
  @moduledoc """
  A plugin field type that stores a whole number of any size, typed for
  GraphQL as `:int` (test fixture, #2855): its filters and sorts compare the
  stored JSON number as a number, so `9` sorts before `10`.
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def graphql_kind(_definition), do: :int

  @impl Kiln.FieldType
  def input_type, do: "number"

  @impl Kiln.FieldType
  def cast(value, _definition) when is_integer(value), do: {:ok, value}

  def cast(value, _definition) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {score, ""} -> {:ok, score}
      _other -> {:error, "must be a whole number"}
    end
  end

  def cast(_value, _definition), do: {:error, "must be a whole number"}
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Weight do
  @moduledoc """
  A plugin field type that stores a JSON number with a fraction, typed for
  GraphQL as `:float` (test fixture, #2855).
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def graphql_kind(_definition), do: :float

  @impl Kiln.FieldType
  def input_type, do: "number"

  @impl Kiln.FieldType
  def cast(value, _definition) when is_number(value), do: {:ok, value / 1}

  def cast(value, _definition) when is_binary(value) do
    case Kiln.FieldType.parse_float(String.trim(value)) do
      {weight, ""} -> {:ok, weight}
      _other -> {:error, "must be a number"}
    end
  end

  def cast(_value, _definition), do: {:error, "must be a number"}
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Toggle do
  @moduledoc """
  A plugin field type that stores a JSON boolean, typed for GraphQL as
  `:boolean` (test fixture, #2855).
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def graphql_kind(_definition), do: :boolean

  @impl Kiln.FieldType
  def input_type, do: "checkbox"

  @impl Kiln.FieldType
  def cast(value, _definition) when is_boolean(value), do: {:ok, value}
  def cast("true", _definition), do: {:ok, true}
  def cast("false", _definition), do: {:ok, false}
  def cast(_value, _definition), do: {:error, "must be true or false"}
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Deadline do
  @moduledoc """
  A plugin field type that stores an ISO 8601 date, typed for GraphQL as
  `:date` (test fixture, #2855).
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def graphql_kind(_definition), do: :date

  @impl Kiln.FieldType
  def input_type, do: "date"

  @impl Kiln.FieldType
  def cast(%Date{} = value, _definition), do: {:ok, Date.to_iso8601(value)}

  def cast(value, _definition) when is_binary(value) do
    case Date.from_iso8601(String.trim(value)) do
      {:ok, date} -> {:ok, Date.to_iso8601(date)}
      _error -> {:error, "must be a date (YYYY-MM-DD)"}
    end
  end

  def cast(_value, _definition), do: {:error, "must be a date (YYYY-MM-DD)"}
end

defmodule KilnCMS.FixturePlugin.FieldTypes.Mood do
  @moduledoc """
  A plugin field type whose choice of editor input reads a setting beyond
  the type, `multiple` and `format` (test fixture, #2883): a row of faces
  has no empty state, so `c:Kiln.FieldType.widgets/1` offers it on a
  `required` field only. Proves the fields admin asks `widgets/1` with the
  same whole definition the save does, so the cards it shows are the ones
  the save takes.
  """
  use Kiln.FieldType

  @impl Kiln.FieldType
  def description, do: "How a reader felt, in a word."

  @impl Kiln.FieldType
  def cast(value, _definition), do: {:ok, value |> to_string() |> String.trim()}

  @impl Kiln.FieldType
  def widgets(%{required: true}), do: [:words, {:scale, "Scale"}, {:faces, "Faces"}]
  def widgets(_definition), do: [:words, {:scale, "Scale"}]
end

defmodule KilnCMS.FixturePlugin.PanelLive do
  @moduledoc "A plugin admin panel (test fixture) mounted via `admin_routes/0`."
  use KilnCMSWeb, :live_view

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="fixture-panel">
      <h1>Fixture plugin panel</h1>
    </div>
    """
  end
end

defmodule KilnCMS.FixturePlugin.Counter do
  @moduledoc "A plugin supervision child (test fixture)."
  use Agent

  def start_link(_opts), do: Agent.start_link(fn -> 0 end, name: __MODULE__)
end

defmodule KilnCMS.FixturePlugin.ImageBackend do
  @moduledoc """
  A plugin-contributed image backend (test fixture, #1955). Keeps images as
  files in a temp directory — files rather than process state, because the
  variant worker and the transform controller reach it from other processes.

  Inert until a test selects it (`config :kiln_cms, :image_backend`), and
  steered per test through `:fixture_image_backend`:

    * `configured?: false` — installed and selected, but missing settings;
    * `accepts?: false` — declines every upload;
    * `max_bytes: n` — declines an image larger than `n` bytes;
    * `renders?: false` — `render_url/2` answers `:unsupported`;
    * `check: answer` — what `check/0` returns, or a 0-arity function it
      calls (to raise or exit); `{:ok, [{"Stored images", n}]}` by default;
    * `fetch_error: reason` — `fetch/1` answers `{:error, reason}`, as a
      service that is rate-limited or down would.
  """
  use Kiln.ImageBackend

  @host "https://images.fixture.test"

  @impl true
  def name, do: "fixture_images"

  @impl true
  def configured?, do: opt(:configured?, true)

  @impl true
  def accepts?(%{content_type: "image/" <> _, byte_size: size}) do
    max = opt(:max_bytes, nil)
    opt(:accepts?, true) and (is_nil(max) or size <= max)
  end

  def accepts?(_candidate), do: false

  @impl true
  def store(key, path) do
    File.mkdir_p!(root())
    File.cp!(path, file(key))
    {:ok, key}
  end

  @impl true
  def fetch(key) do
    case opt(:fetch_error, nil) do
      nil -> File.read(file(key))
      reason -> {:error, reason}
    end
  end

  @impl true
  def delete(key) do
    File.rm(file(key))
    :ok
  end

  @impl true
  def url(key), do: "#{@host}/#{key}/public"

  @impl true
  def render_url(key, spec) do
    if opt(:renders?, true) do
      trim =
        case spec.crop do
          nil -> ""
          {l, t, w, h} -> ",trim=#{l}:#{t}:#{w}:#{h}"
        end

      {:ok, "#{@host}/#{key}/w=#{spec.width},h=#{spec.height},f=#{spec.format}#{trim}"}
    else
      :unsupported
    end
  end

  @impl true
  def csp_hosts, do: [@host]

  @impl true
  def check do
    case opt(:check, nil) do
      nil -> {:ok, [{"Stored images", root() |> File.ls() |> stored_count()}]}
      answer when is_function(answer, 0) -> answer.()
      answer -> answer
    end
  end

  defp stored_count({:ok, files}), do: files |> length() |> Integer.to_string()
  defp stored_count({:error, _}), do: "0"

  # Recognises its own delivery URLs, variant segment or none — the shape an
  # import that recorded them would carry.
  @impl true
  def key_for_url(@host <> "/" <> rest) do
    case String.split(rest, "/") do
      [key | _variant] when key != "" -> {:ok, key}
      _ -> :error
    end
  end

  def key_for_url(_url), do: :error

  @doc "Whether the backend holds `key` — for assertions."
  def stored?(key), do: File.exists?(file(key))

  defp root, do: Path.join(System.tmp_dir!(), "kiln-fixture-image-backend")
  defp file(key), do: Path.join(root(), Path.basename(key))

  defp opt(key, default),
    do: :kiln_cms |> Application.get_env(:fixture_image_backend, []) |> Keyword.get(key, default)
end

defmodule KilnCMS.FixturePlugin do
  @moduledoc """
  The test-suite plugin (D18): registered in `config/test.exs`, it exercises
  every plugin seam end to end — see `test/kiln/plugins_test.exs`.
  """
  use Kiln.Plugin

  @impl true
  def version, do: "1.2.3"

  @impl true
  def summary, do: "Test fixture exercising every plugin seam."

  @impl true
  def homepage, do: "https://example.com/fixture-plugin"

  @impl true
  def blocks,
    do: [
      KilnCMS.FixturePlugin.CalloutBlock,
      KilnCMS.FixturePlugin.RestrictedRequiredBlock,
      KilnCMS.FixturePlugin.RestrictedRequiredDefaultBlock,
      KilnCMS.FixturePlugin.ProductCardBlock,
      KilnCMS.FixturePlugin.ChecklistBlock,
      KilnCMS.FixturePlugin.NoteBlock
    ]

  @impl true
  def field_types,
    do: [
      KilnCMS.FixturePlugin.FieldTypes.Rating,
      KilnCMS.FixturePlugin.FieldTypes.Tokenless,
      KilnCMS.FixturePlugin.FieldTypes.Exploding,
      KilnCMS.FixturePlugin.FieldTypes.Lookup,
      KilnCMS.FixturePlugin.FieldTypes.Tag,
      KilnCMS.FixturePlugin.FieldTypes.Shapeshifter,
      KilnCMS.FixturePlugin.FieldTypes.Score,
      KilnCMS.FixturePlugin.FieldTypes.Weight,
      KilnCMS.FixturePlugin.FieldTypes.Toggle,
      KilnCMS.FixturePlugin.FieldTypes.Deadline,
      KilnCMS.FixturePlugin.FieldTypes.Mood
    ]

  @impl true
  def image_backends, do: [KilnCMS.FixturePlugin.ImageBackend]

  @impl true
  def nav_items, do: [%{label: "Fixture", path: "/editor/fixture", role: :admin}]

  @impl true
  def admin_routes, do: [{"/editor/fixture", KilnCMS.FixturePlugin.PanelLive, :index}]

  @impl true
  def children, do: [KilnCMS.FixturePlugin.Counter]

  @impl true
  def oban_queues, do: [fixture: 1]
end
