defmodule KilnCMSWeb.ContentEditor.UnsavedList do
  @moduledoc """
  What the editor's page holds that no save has, as the page reports it with
  the form LiveView replays after a reconnect (#3972).

  The new process has only the saved record, so it can't tell the page's
  unsaved text from the page merely being older than the record.
  `assets/js/form_unsaved.js` can, and keeps the answer in the hidden
  `_form_unsaved` input as JSON:

    * `names`: the inputs whose value differs from the last saved one;
    * `focused`: the text input with focus, whose typing the browser keeps and
      sends by itself (`assets/js/form_focus.js`);
    * `texts`: by block id, the documents of the rich-text blocks with something
      unsaved in them, which are no inputs;
    * `structure`: the blocks and column children on the page, when they are not
      the saved ones, else `null` (`structure/2`).

  All of it is client-sent. It decides what is tried and said; the values go
  through the same checks as any change to the form.
  """

  import KilnCMSWeb.ContentEditor.BlockParams, only: [full_blocks_input: 1]

  defstruct names: MapSet.new(), focused: nil, texts: %{}, structure: nil

  @typedoc "Input names, or `:all` for a page that can't say which."
  @type names :: MapSet.t(String.t()) | :all

  @type t :: %__MODULE__{
          names: names(),
          focused: String.t() | nil,
          texts: %{optional(String.t()) => map()},
          structure: [String.t()] | nil
        }

  # No message is longer (Bandit's `max_frame_size`), and the page leaves the
  # texts out before it gets there.
  @max_bytes 8_000_000
  @max_names 20_000

  # Inputs of a panel the new process has closed, with what was entered in it.
  @closed ~r/\A(?:_kiln_inline|_kiln_ref_new|_kiln_reverse_link)\[|\A(?:markdown_source|comment_body|assist_instruction|new_category_name|task_(?:assignee_id|due_on|note|auto_complete)|release_(?:target|action))\z/

  @doc """
  The list, or `:unknown` for a page that sent none (rendered before the deploy
  that brought it) or something that isn't one.
  """
  @spec parse(term()) :: {:ok, t()} | :unknown
  def parse(json) when is_binary(json) and byte_size(json) <= @max_bytes do
    with {:ok, %{"names" => names} = list} when is_list(names) <- Jason.decode(json),
         true <- length(names) <= @max_names,
         focused when is_nil(focused) or is_binary(focused) <- list["focused"],
         structure when is_nil(structure) or is_list(structure) <- list["structure"],
         true <- Enum.all?(names ++ List.wrap(structure), &is_binary/1),
         texts when is_map(texts) <- list["texts"] || %{},
         true <- Enum.all?(Map.values(texts), &is_map/1) do
      {:ok,
       %__MODULE__{
         names: MapSet.new(names),
         focused: focused,
         texts: texts,
         structure: structure
       }}
    else
      _other -> :unknown
    end
  end

  def parse(_other), do: :unknown

  @doc "The names of the content form's own inputs, which a replay can put back."
  @spec form_names(t()) :: names()
  def form_names(%__MODULE__{names: :all}), do: :all

  def form_names(%__MODULE__{names: names}),
    do: MapSet.filter(names, &String.starts_with?(&1, ["form[", "col_child["]))

  @doc "Whether text was in a panel that is closed now, a related record's card say."
  @spec closed_panel?(t()) :: boolean()
  def closed_panel?(%__MODULE__{names: :all}), do: false
  def closed_panel?(%__MODULE__{names: names}), do: Enum.any?(names, &(&1 =~ @closed))

  @doc """
  The ids of the blocks in order, each followed by its columns' children, with a
  `"|"` ahead of every column. The page's own list has the same shape.
  """
  @spec structure(Phoenix.HTML.Form.t(), map()) :: [String.t()]
  def structure(form, block_children) do
    Enum.flat_map(full_blocks_input(form), fn %{"id" => id} ->
      columns =
        for column <- Map.get(block_children, id, []),
            do: ["|" | Enum.map(column["blocks"], & &1["id"])]

      [to_string(id) | List.flatten(columns)]
    end)
  end
end
