defmodule KilnCMSWeb.ContentEditor.FieldEvents do
  @moduledoc """
  The content editor's side of a plugin field type's client hook calling the
  server (#1918, `c:Kiln.FieldType.handle_input_event/3`).

  A hook pushes `"kiln:field_event"`; `start/2` resolves the named field
  against the record's own field definitions and runs the type's callback
  under `start_async/3`, keyed per field. The editor process never waits on a
  plugin's I/O, and a newer event for a field cancels the one still running,
  so a type-ahead answers its latest keystroke rather than its slowest one.
  `handle_async/3` turns the outcome into a `"kiln:field_reply"` push event.

  Only fields attached to the record being edited are reachable: a client can
  name any field it likes, but one the editor didn't load answers an error
  without calling anything.

  A field inside a repeating group or a flexible field is named by the address
  its hook's element carries in `data-field`, resolved against the form as it is
  now, and echoed back unchanged in the reply:

    * `<group>/<row>/<sub-field>`, or `<group>/<sub-field>` for a single group;
    * `<field>/<item id>/<sub-field>` for a flexible item, a nested one adding
      its own list and item id before the sub-field.

  The callback's context holds the sub-field's own definition.
  """

  import Phoenix.LiveView, only: [cancel_async: 2, push_event: 3, start_async: 3]

  alias KilnCMS.ErrorSummary
  alias KilnCMS.FetchError
  alias KilnCMSWeb.ContentEditor.FlexibleItems
  alias KilnCMSWeb.ContentEditor.GroupRows

  require Logger

  @reply "kiln:field_reply"

  @doc """
  Dispatch one `"kiln:field_event"` payload. Returns the socket — with a task
  started, or with an error reply pushed when the field can't answer.
  """
  def start(socket, %{"field" => field, "event" => event} = payload)
      when is_binary(field) and is_binary(event) do
    ref = ref(payload)
    params = params(payload)

    case handler(socket, field) do
      {:ok, module, definition} ->
        context = %{
          definition: definition,
          actor: socket.assigns.current_user,
          org: socket.assigns.current_org
        }

        key = async_key(field)

        socket
        |> cancel_async(key)
        |> start_async(key, fn -> {ref, call(module, event, params, context)} end)

      :error ->
        push_event(socket, @reply, %{field: field, ref: ref, error: "unhandled"})
    end
  end

  def start(socket, _payload), do: socket

  @doc """
  Push the outcome of a field event's task back to the hooks. A cancelled
  task (superseded by a newer event) pushes nothing.
  """
  def handle_async({__MODULE__, field}, result, socket) do
    case result do
      {:ok, {ref, {:ok, reply}}} ->
        push_event(socket, @reply, %{field: field, ref: ref, reply: reply})

      {:ok, {ref, {:error, message}}} when is_binary(message) ->
        push_event(socket, @reply, %{field: field, ref: ref, error: message})

      {:ok, {ref, :failed}} ->
        push_event(socket, @reply, %{field: field, ref: ref, error: "failed"})

      {:ok, {ref, other}} ->
        Logger.warning(
          "handle_input_event/3 for field #{inspect(field)} returned #{FetchError.describe(other)}; " <>
            "expected {:ok, reply} or {:error, message}"
        )

        push_event(socket, @reply, %{field: field, ref: ref, error: "failed"})

      # Superseded by a newer event, or the task was killed from outside —
      # `call/4` already turned the callback's own raises into a reply.
      {:exit, _reason} ->
        socket
    end
  end

  # Inside the task, so a raising callback still answers the hook it was
  # asked by (its ref) instead of leaving it waiting.
  defp call(module, event, params, %{definition: definition} = context) do
    module.handle_input_event(event, params, context)
  catch
    kind, reason ->
      Logger.warning(
        "#{inspect(module)}.handle_input_event/3 for field #{inspect(definition.name)} " <>
          "failed: " <>
          FetchError.crash(kind, reason) <> "\n" <> ErrorSummary.stacktrace(__STACKTRACE__)
      )

      :failed
  end

  defp async_key(field), do: {__MODULE__, field}

  defp handler(socket, field) do
    with {:ok, definition} <- definition(socket, String.split(field, "/")),
         module when not is_nil(module) <- KilnCMS.CMS.FieldTypes.get(definition.field_type),
         true <- Code.ensure_loaded?(module),
         true <- function_exported?(module, :handle_input_event, 3) do
      {:ok, module, definition}
    else
      _unhandled -> :error
    end
  end

  defp definition(socket, [name | segments]) do
    case Enum.find(Map.get(socket.assigns, :field_definitions, []), &(&1.name == name)) do
      nil -> :error
      definition when segments == [] -> {:ok, definition}
      definition -> cell(definition, segments, socket)
    end
  end

  defp cell(%{field_type: :group} = group, [sub], socket),
    do: socket.assigns.form |> GroupRows.posted(group.name) |> GroupRows.cell(group, nil, sub)

  defp cell(%{field_type: :group} = group, [index, sub], socket) do
    case Integer.parse(index) do
      {index, ""} ->
        socket.assigns.form |> GroupRows.posted(group.name) |> GroupRows.cell(group, index, sub)

      _no_position ->
        :error
    end
  end

  defp cell(%{field_type: :flexible} = field, segments, socket) do
    {item, [sub]} = Enum.split(segments, -1)

    socket.assigns.form
    |> FlexibleItems.posted(field.name)
    |> FlexibleItems.cell(field, item, sub)
  end

  defp cell(_definition, _segments, _socket), do: :error

  # Echoed back verbatim so the hook can match a reply to its request; only
  # scalars, so a client can't make the server hold or re-send a big payload.
  defp ref(%{"ref" => ref}) when is_integer(ref) or (is_binary(ref) and byte_size(ref) <= 64),
    do: ref

  defp ref(_payload), do: nil

  defp params(%{"params" => %{} = params}), do: params
  defp params(_payload), do: %{}
end
