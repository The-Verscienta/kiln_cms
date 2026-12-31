defmodule Kiln.FieldType do
  @moduledoc """
  The contract for a **plugin-contributed custom field type** (decision D18 —
  the custom-field-type registry).

  Core field types (`:string`, `:integer`, `:media`, …) are built into
  `KilnCMS.CMS.FieldDefinition` and `KilnCMS.CMS.Changes.ApplyCustomFields`. A
  plugin adds its own — a star rating, a color, a coordinate pair — by
  declaring a module:

      defmodule Ratings.FieldTypes.StarRating do
        use Kiln.FieldType

        @impl Kiln.FieldType
        def cast(value, _definition) do
          case Integer.parse(to_string(value)) do
            {n, ""} when n in 1..5 -> {:ok, n}
            _ -> {:error, "must be a whole number from 1 to 5"}
          end
        end

        @impl Kiln.FieldType
        def input_type, do: "number"

        @impl Kiln.FieldType
        def input_attrs(_definition), do: %{min: 1, max: 5}
      end

  and listing it from its plugin entry module:

      @impl Kiln.Plugin
      def field_types, do: [Ratings.FieldTypes.StarRating]

  Admins then pick the type in the fields admin (`/editor/fields`) like any
  core type. `cast/2` runs on every content write — the returned value must be
  **JSON-native** (string / number / boolean / map / list of those), because
  it's stored in the `custom_fields` jsonb column and served on delivery
  as-is. The content editor renders the field as
  `<input type={input_type()} {input_attrs(definition)}>`, so standard HTML
  input kinds (number, color, range, …) come free.

  ## Composite values

  A type whose value is a **map of parts** (a coordinate pair, a price and a
  currency) declares those parts with `c:input_parts/1`. The editor then
  renders one labelled input per part, named into the field's own map
  (`…[custom_fields][<field>][<part>]`), and `cast/2` receives that map —
  string-keyed, values as submitted. `KilnCMS.CMS.FieldTypes.Geolocation` is
  the worked example. A type needing more than a grid of inputs (a map picker,
  a bespoke chooser) can attach a client hook to its input (below); one that
  needs a whole page of its own should ship an admin LiveView instead.

  ## Client hooks

  A type that wants behaviour in the browser (an address type-ahead, a map
  picker, a lookup against an external registry) declares `c:input_hook/1`.
  The editor then wraps the field's input(s) in

      <div id="cf-hook-<name>" phx-hook={hook}
           data-field="<name>" data-config={JSON of data}>

  so the hook sees every part of a composite field, not only one `<input>`.

  A field inside a repeating group's row or a flexible field's item gets its own
  element, whose `data-field` is the **address** of that cell
  (`locations/2/hours`), not the field's bare name. Treat it as opaque: send it
  back as `field` and compare replies with it, as below, and the hook works in
  both places. The callbacks are handed the sub-field's own definition, so
  `definition.name` is its name wherever it sits. (Rows take plugin types from
  the KilnCMS release after 1.19.)

  The hook itself is a **colocated hook** (`Phoenix.LiveView.ColocatedHook`)
  written in the type's own module. `projects/` compiles into the host
  application, so the hook is bundled into the editor's `app.js` at build time
  with the host's own hooks — no asset callback, no runtime-loaded script, and
  nothing for a `script-src 'self'` Content-Security-Policy to object to. A
  colocated hook is registered under its module's name
  (`Clinics.FieldTypes.Address.Autocomplete`), so a plugin's hooks cannot
  collide with the host's or another plugin's. `colocated_hook/2` spells that
  name; `mix kiln.plugins.doctor` checks it was actually bundled.

      defmodule Clinics.FieldTypes.Address do
        use Kiln.FieldType
        # `use`, not `import`: LiveView bundles colocated hooks only from
        # modules that `use Phoenix.Component`.
        use Phoenix.Component

        @impl Kiln.FieldType
        def input_hook(_definition),
          do: %{hook: Kiln.FieldType.colocated_hook(__MODULE__, "Autocomplete"), data: %{}}

        # Never rendered: compiling the template is what bundles the hook.
        @doc false
        def __hooks__(assigns) do
          ~H'''
          <script :type={Phoenix.LiveView.ColocatedHook} name=".Autocomplete">
            export default {
              mounted() {
                this.ref = 0
                this.handleEvent("kiln:field_reply", ({field, ref, reply, error}) => {
                  if (field !== this.el.dataset.field || ref !== this.ref) return
                  // render `reply` (or `error`) as suggestions …
                })
                // … and on (debounced) input:
                // this.pushEvent("kiln:field_event",
                //   {field: this.el.dataset.field, event: "suggest", params: {q}, ref: ++this.ref})
              }
            }
          </script>
          '''
        end
      end

  A hook works on **its own field's inputs only**. It writes values into them
  and dispatches an `input` event, so the editor form's ordinary change event
  carries them — the server stays the source of truth, and `cast/2` still
  validates whatever the hook filled in. Hooks are not handed the form's
  changeset or other fields' values.

  ## Server calls from a hook

  A hook that needs the server (to call an API whose key must not reach the
  browser) pushes `"kiln:field_event"` with `field`, `event`, `params` and a
  `ref` of its choosing. The editor checks that `field` names a custom field of
  the record being edited, then runs `c:handle_input_event/3` **in a task**,
  so a slow lookup never stalls the editor. The result comes back as a
  `"kiln:field_reply"` push event carrying the same `field` and `ref` plus
  either `reply` (from `{:ok, reply}`) or `error`. A newer event for the same
  field cancels an older one still in flight, so a type-ahead always shows the
  answer to the latest keystroke. Every hook on the page receives every reply;
  filter on `field` and `ref`.

  `data-config` is rendered into the page — never put a secret in
  `c:input_hook/1`'s `data`.

  ## A choice of editor input

  A type that can be edited in more than one way (a rating as a number box or
  as stars) lists those ways with `c:widgets/1`, the default first. The
  fields admin then offers them under "Editor input", and the admin's pick is
  stored on the field definition as a string. Only the editor reads it: read
  it back with `widget/2` inside `c:input_attrs/1`, `c:input_parts/1` or
  `c:input_hook/1` and render the difference there. `c:input_type/0` takes no
  definition, so a widget cannot change the HTML `type` of the input.

  ## Lists

  A field of a core scalar type (`:string`, `:integer`, `:date`, …) can be
  made a list in the fields admin ("A list"). A plugin type opts into the
  same by defining `c:multiple?/0` to return `true`:

      @impl Kiln.FieldType
      def multiple?, do: true

  Its fields then get the list toggle and the item bounds, and a list field
  stores a JSON array of items. The rules:

    * `c:cast/2` runs **once per item**, with a definition whose `multiple` is
      `false`, so it casts one value exactly as for a single field. An item's
      cast result must be one string or one number; any other result (a map,
      a list, a boolean) refuses the write.
    * The type must be a **scalar**: `c:input_parts/1` must return `[]`. A
      composite value is a repeating `:group` field's job.
    * `c:json_schema/1` and `c:graphql_kind/1` describe **one item**. The host
      wraps the item schema in an array (dropping `null` from it) and serves a
      list of the GraphQL kind.
    * The editor renders a generic list input whose item inputs use
      `c:input_type/0` and `c:input_attrs/1`. `c:input_hook/1` is not attached
      to a list field's item inputs. Pasting several lines adds one item per
      line, except for a picker `c:input_type/0` (date, time, color, …).
    * Every write splits a string item on line breaks, as for KilnCMS's own
      list types: an API client sending `["a\\nb"]` stores two items, each
      cast on its own. A type whose single value may contain a line break
      should not take lists.
    * Repeated items are kept unless `c:unique_items?/0` returns `true`; then
      items equal after `c:cast/2` are dropped, keeping the first.
    * Both answers are read when KilnCMS compiles, not per request, and must
      not depend on anything but the module itself.

  A type that later stops taking lists does not lose data: a list field of
  that type keeps its stored lists, which are served as they are but can't be
  changed until an admin saves the field as a single value (keeping each
  record's first item) or deletes it.

  Added in `kiln_plugin` 1.6 (`{:kiln_plugin, "~> 1.6"}`).

  ## Built-in types

  `:geolocation`, `:computed`, `:datetime_range`, `:recurrence` and the format
  types `:email`, `:telephone`, `:color`, `:slug`, `:time`, `:json`, `:range`,
  `:key_value`, `:link`, `:address` and `:business_hours` ship
  in-tree and are implemented against this very contract rather than
  special-cased in the host — they're the reference implementations, and they
  register through
  `KilnCMS.CMS.FieldTypes.builtin/0` exactly as a plugin's do through
  `c:Kiln.Plugin.field_types/0`. Their names are reserved: a plugin may not
  reuse them (`mix kiln.plugins.doctor`).
  """

  @doc """
  The type's machine name — the `field_type` value stored on
  `FieldDefinition` rows. Must not collide with a core type or another
  plugin's (checked by `mix kiln.plugins.doctor`). Defaults to the module's
  last segment, underscored (`My.FieldTypes.StarRating` → `:star_rating`).
  """
  @callback name() :: atom()

  @doc "Human label shown in the fields admin. Defaults to the humanized name."
  @callback label() :: String.t()

  @doc """
  One or two sentences shown under the type picker in the fields admin once an
  admin selects this type: what the field holds and what it is for ("A colour,
  picked from a swatch. For brand accents or a category's badge colour."). A
  plain string, like `c:label/0`. Defaults to `nil`, which shows nothing.
  """
  @callback description() :: String.t() | nil

  @doc """
  Coerce + validate one submitted value against a definition. Called with the
  raw form/API value (never blank — blank handling, `required`, and `default`
  are the host's job). Return a JSON-native value or a human message.
  """
  @callback cast(value :: term(), definition :: struct()) ::
              {:ok, term()} | {:error, String.t()}

  @doc ~S(The HTML `type` for the editor's `<input>`. Defaults to `"text"`.)
  @callback input_type() :: String.t()

  @doc """
  Extra HTML attributes for the editor's `<input>` (e.g. `%{min: 1, max: 5}`),
  per definition. Defaults to none.
  """
  @callback input_attrs(definition :: struct()) :: %{optional(atom()) => term()}

  @typedoc """
  One part of a composite field's editor widget: the key it occupies inside the
  field's value map, its label, its HTML input `type`, and any extra input
  attributes.
  """
  @type input_part :: %{
          required(:key) => String.t(),
          required(:label) => String.t(),
          optional(:type) => String.t(),
          # Whether this part carries the definition's `required` flag. Defaults
          # to true; set false for a part that stays optional even when the
          # field as a whole is required (a geolocation's place name or zoom).
          optional(:required?) => boolean(),
          optional(:attrs) => %{optional(atom()) => term()},
          # For `type: "select"`: the `{value, label}` choices, blank one first.
          optional(:options) => [{String.t(), String.t()}],
          # A short, translatable help line under the control (a placeholder is
          # not translatable); wired to it by `aria-describedby`.
          optional(:help) => String.t()
        }

  @doc """
  The parts of a **composite** value, rendered as one labelled input each and
  submitted as a map under the field's own key. Defaults to `[]` — a single
  `<input>` of `c:input_type/0`.
  """
  @callback input_parts(definition :: struct()) :: [input_part()]

  @doc ~S"""
  Extra `Kiln.Tokens` (#468) definitions this type can offer beyond the
  generic `[field:<name>]` substitution the slug/alias pattern engine
  (`KilnCMS.Slug.Pattern`) already gives every custom field for free — that
  generic path slugifies a scalar value and expands a map/list one empty,
  which is the honest answer for most types but not a **composite** one (a
  coordinate pair, a price-and-currency): those want to expose their own
  named parts (`[field:location.lat]`) or a custom string form instead of
  going blank.

  Defaults to `[]`. **Live since #804**: `KilnCMS.CMS.Slugs.type_token_definitions/1`
  collects these from the field definitions attached to a content type, and both
  the slug/alias derivation and the save-time pattern validation expand against
  them alongside the built-in vocabulary.

  Three rules, and the first two are traps rather than niceties:

    * **Scope the match to the field's own name, anchored.** `definition.name`
      is in scope, so `~r/\Afield:#{definition.name}\.lat\z/` rather than a
      bare `"field:lat"` or an unanchored `~r/field:lat/`. Nothing enforces
      this: `Kiln.Tokens.expand/3` takes the *first* matching definition, so a
      loose matcher on a type used by two fields of one content type
      deterministically resolves both to whichever field is collected first,
      with no error anywhere.
    * **Your name must contain a `.`, or the built-in swallows it.** The
      built-in `[field:<name>]` family matches `~r/\Afield:[a-z0-9_]+\z/` and
      is tried first, so a definition matching `"field:price_amount"` never
      runs — the generic path resolves it to the (absent) custom-field value
      and expands empty, and validation still answers `:ok`, so the operator
      sees no error. Dotted names like `field:price.amount` are outside the
      built-in's character class and reach you.
    * **Built-ins cannot be shadowed the other way either.** A type redefining
      `[title]` is ignored rather than surprising a pattern author.

  The field must exist before a pattern may name its token — until then nothing
  claims it and save-time validation truthfully rejects it as unknown.

  Building the list cannot fail a save: `KilnCMS.CMS.Slugs.type_token_definitions/1`
  rescues, and the type contributes nothing. **The `resolve` closures you return
  are also rescued per token** (`Kiln.Tokens.expand/3`), so one that raises on an
  unexpected context expands empty rather than taking down the write — but write
  them total anyway, since an expansion that silently vanishes becomes a slug
  that silently changes shape.
  """
  @callback tokens(definition :: struct()) :: [Kiln.Tokens.definition()]

  @doc """
  The JSON Schema for this type's **delivered** value (#430).

  `KilnCMS.SchemaExport` otherwise infers a shape from the editor widget —
  `c:input_parts/1` for a composite, `c:input_type/0` for a scalar. That
  inference is a guess about the *form*, and `c:cast/2` is free to disagree
  with it: `KilnCMS.CMS.FieldTypes.Recurrence` renders its exclusion dates as
  one text input but stores a **list**, and
  `KilnCMS.CMS.FieldTypes.Computed` renders a formula but stores whatever the
  expression evaluated to — a number, a boolean, a string.

  Implement this when `cast/2`'s return value is not what the widget suggests.
  Anything you return is used verbatim, so it should describe the JSON that
  reaches `custom_fields` on the fired artifact, `null` included.

  Optional: a type whose stored value matches its widget needs nothing here.
  """
  @callback json_schema(definition :: struct()) :: map()

  @typedoc """
  How the GraphQL API types a field's value: see `c:graphql_kind/1`.
  """
  @type graphql_kind ::
          :string | :int | :float | :boolean | :date | :datetime | :json

  @doc """
  The GraphQL kind of this type's **delivered** value (#2290): which typed
  accessor (`customString`, `customInt`, `customFloat`, `customBoolean`,
  `customDate`, `customDateTime`) returns it, and which `CustomFieldValue`
  member `fields(names:)` wraps it in.

  Implement this when the value `c:cast/2` stores is a plain scalar of one of
  those kinds (`StarRating` stores an integer: `:int`). `:json` is the answer
  for anything else — a map, a list, a mixed shape — and is what a type with no
  implementation gets, so a type never has to answer. Any other return is
  treated as `:json`.

  A `multiple` field is always a list of this kind; the host handles that.

  The kind also decides how a `custom_filter` or `customWhere` operand on the
  field compares: as a value of an `:int`, `:float`, `:boolean` or `:date`
  kind when it is one, and as the text sent otherwise (see "Filters on a plugin
  field type" in the KilnCMS
  [content-modeling guide](https://github.com/The-Verscienta/kiln_cms/blob/main/docs/extending-content.md#filters-on-a-plugin-field-type)).

  Optional, and not defaulted by `use Kiln.FieldType` (the host probes for it
  with `function_exported?/3`). A type compiled against an older `kiln_plugin`
  has no such function and is served as `:json`. Added in `kiln_plugin` 1.4.
  """
  @callback graphql_kind(definition :: struct()) :: graphql_kind()

  @typedoc """
  One editor input a type offers (see `c:widgets/1`): a machine name, or a
  name and the label the fields admin shows for it.
  """
  @type widget :: atom() | {atom(), String.t()}

  @doc """
  The editor inputs an admin may choose between for a field of this type
  (kiln_cms#2284), the default first: `[:number, {:stars, "Stars"}]`.

  The fields admin offers them as the field's "Editor input" and stores the
  pick as a string on the definition (`widget`). Nothing else reads it:
  `c:cast/2`, storage and delivery are the same whichever is chosen. The type
  renders the difference itself, by asking `widget/2` inside `c:input_attrs/1`,
  `c:input_parts/1` or `c:input_hook/1`:

      @impl Kiln.FieldType
      def widgets(_definition), do: [:number, {:stars, "Stars"}]

      @impl Kiln.FieldType
      def input_attrs(definition) do
        case Kiln.FieldType.widget(definition, __MODULE__) do
          "stars" -> %{min: 1, max: 5, "data-widget": "stars"}
          _number -> %{min: 1, max: 5}
        end
      end

  `c:input_type/0` takes no definition, so a widget cannot change the HTML
  `type` of the input.

  `definition` is the whole field definition as the write would store it,
  every setting included (`name`, `required`, `validation`, `multiple`, …),
  and the host asks with the same one everywhere: the fields admin asks
  with the admin's unsaved settings over the stored ones, so the choices
  follow the form as it is edited, and the save checks the stored pick
  against what that same definition offers. A list that reads any setting
  therefore offers on the page exactly what the save accepts. A pick the
  settings stop offering is dropped back to the default; one written through
  the API is refused. A field holding a list (`multiple`) never asks: it uses
  the generic list input.

  A name is a machine name (lowercase letters, digits and underscores,
  starting with a letter) and a label a plain string; a name with no label is
  shown humanized. `[]`, or one entry, offers no choice.
  `mix kiln.plugins.doctor` checks the shape.

  Optional, and not defaulted by `use Kiln.FieldType` (the host probes for it
  with `function_exported?/3`): a type without it offers no choice. Added in
  `kiln_plugin` 1.4.
  """
  @callback widgets(definition :: struct()) :: [widget()]

  @doc """
  Whether a field of this type may hold a **list** of values (see "Lists"
  above). Return `true` to opt in; the fields admin then offers "A list" for
  it.

  Optional, and not defaulted by `use Kiln.FieldType` (the host probes for it
  with `function_exported?/3`): a type without it, or answering anything but
  `true`, holds one value. Read once, when KilnCMS compiles. Added in
  `kiln_plugin` 1.6.
  """
  @callback multiple?() :: boolean()

  @doc """
  Whether a list of this type drops **repeated** items: `true` keeps the first
  of the items equal after `c:cast/2`, and the schema export marks the array
  `uniqueItems`. Means nothing without `c:multiple?/0`.

  Optional, and not defaulted by `use Kiln.FieldType`: a type without it keeps
  repeats (a quantity may repeat on purpose). Read once, when KilnCMS
  compiles. Added in `kiln_plugin` 1.6.
  """
  @callback unique_items?() :: boolean()

  @typedoc "A client hook for the field's editor widget: see `c:input_hook/1`."
  @type input_hook :: %{required(:hook) => String.t(), optional(:data) => map()}

  @doc """
  The client hook to attach to this field's editor widget, or `nil` for none
  (see "Client hooks" above). `hook` is the hook's registered name — for a
  colocated hook, `colocated_hook/2`; `data` is JSON-encoded into the
  wrapper's `data-config` attribute, so it must be JSON-encodable and is
  **public**. Defaults to `nil`.

  A raise here is contained: the editor logs it and renders the field without
  its hook.
  """
  @callback input_hook(definition :: struct()) :: input_hook() | nil

  @doc """
  Answer a `"kiln:field_event"` pushed by this type's hook (see "Server calls
  from a hook" above). `event` and `params` are what the hook sent; `context`
  carries the field's `:definition`, the editing `:actor` and the `:org`.

  Runs in a task linked to the editor, never in the editor process itself.
  Return `{:ok, reply}` with a JSON-encodable reply, or `{:error, message}`;
  the hook receives one or the other. A raise or exit reaches the hook as a
  generic error and is logged. Bound your own I/O with a timeout: nothing else
  stops a hung request except the editor closing or a newer event for the
  same field.

  Treat `params` as untrusted input — any signed-in editor of the record can
  push any event.
  """
  @callback handle_input_event(event :: String.t(), params :: map(), context :: map()) ::
              {:ok, term()} | {:error, String.t()}

  @doc ~S"""
  The registered name of a colocated hook declared in `module` as
  `<script :type={ColocatedHook} name=".Name">` — the string
  `c:input_hook/1` returns as `hook`.

      iex> Kiln.FieldType.colocated_hook(Clinics.FieldTypes.Address, "Autocomplete")
      "Clinics.FieldTypes.Address.Autocomplete"
  """
  @spec colocated_hook(module(), String.t()) :: String.t()
  def colocated_hook(module, name) when is_atom(module) and is_binary(name),
    do: "#{inspect(module)}.#{String.trim_leading(name, ".")}"

  @doc ~S"""
  The widget `definition` uses, out of the ones `module` offers through
  `c:widgets/1`: the stored `widget` while `module` still offers it, else the
  first one, else `nil` (a module without `c:widgets/1`, or one offering
  none). Always a string, as the definition stores it.

      iex> defmodule Doc.StarRating do
      ...>   use Kiln.FieldType
      ...>   def cast(value, _definition), do: {:ok, value}
      ...>   def widgets(_definition), do: [:number, {:stars, "Stars"}]
      ...> end
      iex> Kiln.FieldType.widget(%{widget: "stars"}, Doc.StarRating)
      "stars"
      iex> Kiln.FieldType.widget(%{widget: nil}, Doc.StarRating)
      "number"
      iex> Kiln.FieldType.widget(%{widget: "dropped"}, Doc.StarRating)
      "number"
  """
  @spec widget(map(), module()) :: String.t() | nil
  def widget(definition, module) when is_map(definition) and is_atom(module) do
    offered = offered_widgets(definition, module)

    stored = Map.get(definition, :widget)
    stored = if is_atom(stored) and not is_nil(stored), do: Atom.to_string(stored), else: stored

    if stored in offered, do: stored, else: List.first(offered)
  end

  # Read the list exactly as the host does (`KilnCMS.CMS.FieldWidgets`): a
  # malformed entry, a name that isn't a machine name, or a repeat is
  # dropped, and a raise offers nothing. Otherwise the editor could render a
  # different default from the one the fields admin shows as chosen.
  defp offered_widgets(definition, module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :widgets, 1),
      do: definition |> module.widgets() |> widget_names(),
      else: []
  rescue
    _exception -> []
  end

  @widget_name ~r/\A[a-z][a-z0-9_]*\z/

  defp widget_names(widgets) when is_list(widgets) do
    widgets
    |> Enum.flat_map(fn
      {name, label} when is_atom(name) and is_binary(label) -> widget_name(name)
      name when is_atom(name) -> widget_name(name)
      _other -> []
    end)
    |> Enum.uniq()
  end

  defp widget_names(_widgets), do: []

  defp widget_name(name) when name in [nil, true, false], do: []

  defp widget_name(name) do
    name = Atom.to_string(name)
    if Regex.match?(@widget_name, name), do: [name], else: []
  end

  # `input_parts/1`, `tokens/1` and `description/0` were added after this
  # contract shipped.
  # `use Kiln.FieldType` defaults them, but a plugin that hand-rolls
  # `@behaviour Kiln.FieldType` is explicitly sanctioned (`mix
  # kiln.plugins.doctor` requires only `cast/2` and `name/0`), and such a
  # module would otherwise fail to compile under `--warnings-as-errors` on
  # upgrade. Optional here, defaulted there.
  # `json_schema/1` is deliberately *not* defaulted by `use Kiln.FieldType`:
  # `KilnCMS.SchemaExport` probes for it with `function_exported?` and falls
  # back to widget inference, so defining a default would mean every type
  # silently claiming to describe itself.
  # `graphql_kind/1` (#2290) is the same: the host probes for it and serves
  # `:json` when absent, so a default would claim every type is a scalar.
  # `input_hook/1` (#1918) is the same story: defaulted to `nil` by `use`.
  # `handle_input_event/3` is not defaulted — the editor probes for it, and a
  # type without one answers its hook's events with an error.
  # `widgets/1` (kiln_cms#2284) is not defaulted either: the host probes for
  # it, and a default would have every type claim a choice of editor input.
  # `multiple?/0` and `unique_items?/0` (kiln_cms#2680) are not defaulted
  # either: the host probes for them, and a type without them holds one value.
  @optional_callbacks input_parts: 1,
                      tokens: 1,
                      json_schema: 1,
                      graphql_kind: 1,
                      description: 0,
                      input_hook: 1,
                      handle_input_event: 3,
                      widgets: 1,
                      multiple?: 0,
                      unique_items?: 0

  @doc ~S"""
  `Float.parse/1`, made total — the numeric parse a custom field type's
  `c:cast/2` should reach for instead of the standard-library call.

  Same contract as `Float.parse/1`: `{float, remainder}` on success, `:error`
  otherwise.

      iex> Kiln.FieldType.parse_float("1.5")
      {1.5, ""}

      iex> Kiln.FieldType.parse_float("2.5kg")
      {2.5, "kg"}

      iex> Kiln.FieldType.parse_float("not a number")
      :error

  `Float.parse/1` itself is **not** total, and *how* it fails is toolchain-
  dependent: on a literal that overflows a double it returns the bare atom
  `:error` on Elixir 1.20 but **raises** `ArgumentError` out of
  `:erlang.list_to_float/1` on 1.19 (what `.tool-versions` pinned until the
  move to 1.20). A `cast/2` runs on every content write, including public
  ones, so there the difference is a validation message on one toolchain and a
  500 on the other. Both failures are normalized to `:error` here, so a field
  type's behaviour does not depend on which Elixir compiled it.

      Kiln.FieldType.parse_float(String.duplicate("9", 400) <> ".0")
      #=> :error

  `KilnCMS.CMS.FieldTypes.Geolocation` and the example overlay's money type
  (`projects/example/field_types/money.ex`) both parse their parts through
  this.
  """
  @spec parse_float(String.t()) :: {float(), binary()} | :error
  def parse_float(text) when is_binary(text) do
    Float.parse(text)
  rescue
    ArgumentError -> :error
  end

  defmacro __using__(_opts) do
    quote do
      @behaviour Kiln.FieldType

      @impl Kiln.FieldType
      # `My.FieldTypes.StarRating` → :star_rating. `String.to_atom` is safe
      # here: it runs on the module's own name (compile-time code, D4 — no
      # user input), never per-request.
      # sobelow_skip ["DOS.StringToAtom"]
      def name do
        __MODULE__
        |> Module.split()
        |> List.last()
        |> Macro.underscore()
        |> String.to_atom()
      end

      @impl Kiln.FieldType
      def label do
        name() |> to_string() |> String.replace("_", " ") |> String.capitalize()
      end

      @impl Kiln.FieldType
      def description, do: nil

      @impl Kiln.FieldType
      def input_type, do: "text"

      @impl Kiln.FieldType
      def input_attrs(_definition), do: %{}

      @impl Kiln.FieldType
      def input_parts(_definition), do: []

      @impl Kiln.FieldType
      def tokens(_definition), do: []

      @impl Kiln.FieldType
      def input_hook(_definition), do: nil

      defoverridable name: 0,
                     label: 0,
                     description: 0,
                     input_type: 0,
                     input_attrs: 1,
                     input_parts: 1,
                     tokens: 1,
                     input_hook: 1
    end
  end
end
