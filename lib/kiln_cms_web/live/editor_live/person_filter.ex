defmodule KilnCMSWeb.EditorLive.PersonFilter do
  @moduledoc """
  The person picker of the content list's add-a-condition form (#3937): the
  value of a condition on a `:user` field, single or `multiple`, is chosen
  from the site's people instead of typed as an id, and a condition's chip
  shows the person's name.

  The people are the roster the editor's own person input offers
  (`KilnCMSWeb.ContentEditor.Shared.site_roster/2`): everyone with a role on
  the current site. `roster/2` keeps an id, a label and a folded email of
  each, never the account.

  What a label shows, and what a search matches:

    * a person's label is their name, or their email when they have no name
      (`Shared.user_label/1`). A named person's email is never drawn;
    * people who would share a label are told apart by a short prefix of
      their account id, `"Alex Kim (a3f9)"`, never by an email;
    * a search matches a label by substring. A **named** person is found by
      email only when the query is their whole address: a substring match
      would let an editor recover a colleague's address a character at a time.

  An id that is not on the roster has one label, "Unknown person", whether the
  account is gone, belongs to another site or never existed: `label/2`,
  `chip_label/3` and `member?/2` are one map lookup for every case, so neither
  the text nor the time taken tells them apart.

  Everything here but `roster/2` is a pure function; `picker/1` draws the
  combobox (WAI-ARIA 1.2, a listbox popup) that `assets/js/person_filter.js`
  adds the keys to.
  """
  use KilnCMSWeb, :html

  alias KilnCMS.CMS.ListFieldQuery
  alias KilnCMSWeb.ContentEditor.Shared

  # How many options the popup lists; the rest are counted, not drawn.
  @max_options 20

  # The shortest id prefix a duplicate label is told apart by, and the whole
  # id (a UUID without its dashes).
  @min_suffix 4
  @max_suffix 32

  @typedoc "One person of the roster."
  @type person :: %{id: String.t(), label: String.t(), email: String.t(), named?: boolean()}

  @typedoc "The site's people as the picker and the chips read them."
  @type roster :: %{people: [person()], by_id: %{String.t() => {String.t(), String.t()}}}

  @doc "How many options the popup lists at most."
  @spec max_options() :: pos_integer()
  def max_options, do: @max_options

  @doc """
  The people a condition on one of `definitions`' `:user` fields may name, on
  the site `org`. `nil`, with no read, when none of them is a `:user` field
  the list can filter.
  """
  @spec roster(term(), [map()]) :: roster() | nil
  def roster(org, definitions) do
    case Enum.filter(definitions, &person_field?/1) do
      [] -> nil
      fields -> org |> Shared.site_roster(fields) |> build()
    end
  end

  @doc """
  A roster of `accounts` (maps with `id`, `name` and `email`), in their order:
  `roster/2` without its read.
  """
  @spec build([map()]) :: roster()
  def build(accounts) do
    people =
      accounts
      |> Enum.map(fn account ->
        %{
          id: account.id,
          base: Shared.user_label(account),
          email: account.email |> to_string() |> fold(),
          named?: named?(account),
          hex: String.replace(account.id, "-", ""),
          suffix: 0
        }
      end)
      |> distinguish()

    %{
      people:
        Enum.map(people, &%{id: &1.id, label: full(&1), email: &1.email, named?: &1.named?}),
      by_id: Map.new(people, &{&1.id, {&1.base, suffix(&1)}})
    }
  end

  # The rule of `Shared.user_label/1`: a name that is a non-empty string.
  defp named?(%{name: name}) when is_binary(name) and name != "", do: true
  defp named?(_account), do: false

  # Lengthens the id prefix of everyone who shares a FINAL label, until no two
  # people do: a person may be named "Alex Kim (a3f9)", or as someone else's
  # email. It ends: a prefix only grows, up to the whole id, and two different
  # whole ids never give one label.
  defp distinguish(people) do
    shared =
      people
      |> Enum.frequencies_by(&full/1)
      |> Enum.filter(fn {_label, count} -> count > 1 end)
      |> MapSet.new(&elem(&1, 0))

    grown =
      Enum.map(people, fn person ->
        if full(person) in shared and person.suffix < @max_suffix,
          do: %{person | suffix: max(person.suffix + 1, @min_suffix)},
          else: person
      end)

    if grown == people, do: people, else: distinguish(grown)
  end

  defp full(person), do: person.base <> suffix(person)

  defp suffix(%{suffix: 0}), do: ""
  defp suffix(%{suffix: length, hex: hex}), do: " (" <> String.slice(hex, 0, length) <> ")"

  defp unknown, do: {gettext("Unknown person"), ""}

  defp entry(%{by_id: by_id}, id) when is_binary(id), do: Map.get(by_id, id)
  defp entry(_roster, _id), do: nil

  @doc """
  The label of the person `id` names, or "Unknown person" for an id that is
  not on `roster` (and for no roster at all).
  """
  @spec label(roster() | nil, term()) :: String.t()
  def label(roster, id) do
    {base, suffix} = entry(roster, id) || unknown()
    base <> suffix
  end

  @doc """
  `label/2` shortened to `limit` characters for a chip: the name is cut, the
  suffix that tells two people apart is kept whole.
  """
  @spec chip_label(roster() | nil, term(), pos_integer()) :: String.t()
  def chip_label(roster, id, limit) do
    {base, suffix} = entry(roster, id) || unknown()
    String.slice(base, 0, max(limit - String.length(suffix), 1)) <> suffix
  end

  @doc "Whether `id` names a person on `roster`."
  @spec member?(roster() | nil, term()) :: boolean()
  def member?(roster, id), do: entry(roster, id) != nil

  @doc """
  The people `query` matches, at most `max_options/0` of them in label order,
  and how many more there are. A blank query matches everyone.
  """
  @spec search(roster() | nil, term()) :: {[person()], non_neg_integer()}
  def search(%{people: people}, query) do
    folded = if is_binary(query), do: query |> String.trim() |> fold(), else: ""
    matches = if folded == "", do: people, else: Enum.filter(people, &matches?(&1, folded))
    {shown, rest} = Enum.split(matches, @max_options)
    {shown, length(rest)}
  end

  def search(_roster, _query), do: {[], 0}

  defp matches?(person, folded) do
    String.contains?(fold(person.label), folded) or (person.named? and person.email == folded)
  end

  defp fold(text), do: String.downcase(text)

  @doc """
  Whether a condition `op` on the field `definition` takes a person: a `:user`
  field, and an op the field offers other than the item count and the
  emptiness test, which keep their own controls.
  """
  @spec picker?(map() | nil, term()) :: boolean()
  def picker?(%{} = definition, op) when is_binary(op) do
    op not in ["count", "null"] and person_field?(definition) and
      op in ListFieldQuery.ops(definition)
  end

  def picker?(_definition, _op), do: false

  defp person_field?(definition) do
    Map.get(definition, :field_type) == :user and ListFieldQuery.list_type(definition) == :user and
      ListFieldQuery.ops(definition) != []
  end

  @doc """
  The combobox. Its inputs join the form `form` by id: they sit inside the
  list's filter form, and forms do not nest.

  The search box has its own change event, so typing never sets the
  condition's value; only a pick does, and it lands in the hidden `value`
  input. `sync` is bumped whenever the server replaces the search text: a
  focused input keeps what was typed through a patch, so the hook writes
  `query` back when `sync` changes.
  """
  attr :id, :string, required: true
  attr :form, :string, required: true
  attr :query, :string, required: true
  attr :value, :string, required: true, doc: "the picked person's id, or \"\""
  attr :picked, :string, required: true, doc: "the picked person's label, or \"\""
  attr :open?, :boolean, required: true
  attr :sync, :integer, required: true
  attr :matches, :list, required: true
  attr :more, :integer, required: true

  def picker(assigns) do
    ~H"""
    <div
      id={@id}
      class="relative mb-2 min-w-56 max-w-full"
      phx-hook="PersonFilter"
      phx-click-away={@open? && "person_filter_close"}
      data-sync={@sync}
      data-query={@query}
      data-picked={@picked}
      data-invalid-message={gettext("Pick a person from the list")}
    >
      <label for={"#{@id}-input"} class="field-label">{gettext("Value")}</label>
      <div class="relative">
        <.icon
          name="hero-magnifying-glass"
          class="pointer-events-none absolute left-2.5 top-1/2 size-4 -translate-y-1/2 text-base-content/70"
        />
        <input
          type="text"
          id={"#{@id}-input"}
          name="person_q"
          form={@form}
          value={@query}
          role="combobox"
          autocomplete="off"
          spellcheck="false"
          aria-autocomplete="list"
          aria-expanded={to_string(@open?)}
          aria-controls={"#{@id}-listbox"}
          aria-describedby={"#{@id}-status"}
          placeholder={gettext("Search by name, or a full email address")}
          maxlength={ListFieldQuery.max_value_length()}
          required
          phx-change="person_filter_search"
          phx-focus="person_filter_open"
          phx-debounce="200"
          data-person-search
          class="field-input pl-8"
        />
      </div>
      <input type="hidden" id={"#{@id}-value"} name="value" form={@form} value={@value} />
      <ul
        :if={@open?}
        id={"#{@id}-listbox"}
        role="listbox"
        aria-label={gettext("Matching people")}
        class="absolute inset-x-0 top-full z-20 mt-1 max-h-72 overflow-y-auto rounded-md border border-base-content/10 bg-base-100 py-1 shadow-lg"
      >
        <li
          :for={person <- @matches}
          id={"#{@id}-opt-#{person.id}"}
          role="option"
          aria-selected="false"
          data-person-option
          data-label={person.label}
          phx-click="person_filter_pick"
          phx-value-id={person.id}
          class="flex cursor-pointer items-center gap-2 px-3 py-1.5 text-sm transition-colors hover:bg-base-200 aria-selected:bg-primary/10"
        >
          <.icon name="hero-user" class="size-4 shrink-0 text-base-content/70" />
          <span class="min-w-0 flex-1 truncate">{person.label}</span>
        </li>
        <li
          :if={@matches == []}
          id={"#{@id}-empty"}
          role="presentation"
          class="px-3 py-2 text-sm text-base-content/70"
        >
          {gettext("No one matches")}
        </li>
        <li
          :if={@more > 0}
          id={"#{@id}-more"}
          role="presentation"
          class="border-t border-base-content/10 px-3 py-1.5 text-xs text-base-content/70"
        >
          {more_text(@more)}
        </li>
      </ul>
      <p id={"#{@id}-status"} class="sr-only" aria-live="polite">
        {status_text(assigns)}
      </p>
    </div>
    """
  end

  defp more_text(more),
    do: ngettext("%{count} more — keep typing", "%{count} more — keep typing", more)

  # What a screen reader hears as the list changes: the pick, or how many
  # people match (with the lines the popup shows that are not options).
  defp status_text(%{open?: false, picked: picked}) when picked != "",
    do: gettext("%{person} picked", person: picked)

  defp status_text(%{open?: false}), do: ""
  defp status_text(%{matches: []}), do: gettext("No one matches")

  defp status_text(%{matches: matches, more: 0}),
    do: ngettext("%{count} person matches", "%{count} people match", length(matches))

  defp status_text(%{matches: matches, more: more}) do
    gettext("%{shown} people shown. %{more}", shown: length(matches), more: more_text(more))
  end
end
