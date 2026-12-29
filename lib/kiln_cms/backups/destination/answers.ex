defmodule KilnCMS.Backups.Destination.Answers do
  @moduledoc """
  What the plugins' backup destination adapters say about themselves
  (#4043): each plugin's `backup_destinations/0`, and each adapter's
  `kind/0`, `label/0`, `fields/0` and `supports/0`.

  All of it is plugin code, read on a save, before a prune and on the
  Destinations tab, so none of it runs in the caller: every callback runs in
  a process of its own (`KilnCMS.Security.Posture.Registry.bounded_read/2`,
  as `location/1` since #3864), all at once under one deadline of
  1000 ms, in the caller's locale. A read takes at most two
  deadlines, one for the plugins' lists and one for their adapters, however
  many there are. Kiln's own adapters are never asked here.

  ## No answer is an answer of its own

  A callback that overran (`:timed_out`), or that raised, exited or
  answered something of the wrong shape (`{:failed, why}`), is kept as that,
  and listed in `unread`. It is never read as "supports nothing" or "not
  installed": the callers decide what a missing answer means, and none of
  them deletes on one.

  A plugin whose list or `kind/0` is missing may own any kind, and the first
  plugin with a kind keeps it. So an adapter listed after one is marked
  `behind` it: `:timed_out` when the one before didn't answer in time (its
  destinations' settings and secrets must not go to another plugin because
  it was slow), `:failed` when it broke, which has always left it out.

  ## Asked once per pass

  `once/1` runs a function in which the first need reads and every later one
  gets the same answers, missing ones included, so a page or a backup step
  that asks a hundred times waits for a slow plugin once. The answers live in
  the calling process, for that call only: they are never shared between
  passes, since a delete must not rest on what a plugin said in another one.
  A backup step's uploads can take hours, so it reads `fresh/1` before it
  deletes anything. Outside both, every `current/0` reads again.
  """

  alias KilnCMS.Backups.DestinationConfig.Fields
  alias KilnCMS.FetchError
  alias KilnCMS.Security.Posture.Registry

  # How long the plugins' callbacks get, all at once: they are constant, or
  # pure and offline (`location/1`), and a save and a page wait for them.
  @timeout_ms 1000

  # The callbacks that say which kinds are whose.
  @placing [:backup_destinations, :kind]

  @usable_kind ~r/\A[a-z0-9_]{1,32}\z/

  @typedoc "What one callback answered."
  @type answer(value) :: {:ok, value} | :timed_out | {:failed, String.t()}

  @typedoc "An installed plugin adapter, one per kind."
  @type adapter :: %{
          module: module(),
          kind: String.t(),
          label: answer(String.t()),
          fields: answer([Fields.field()]),
          supports: answer([atom()]),
          behind: nil | :failed | :timed_out
        }

  @typedoc "A callback that didn't answer: whose, which, and why."
  @type unread :: %{module: module(), callback: atom(), why: :timed_out | {:failed, String.t()}}

  @type t :: %__MODULE__{adapters: [adapter()], unread: [unread()]}

  defstruct adapters: [], unread: []

  @doc """
  Runs `fun` with one read of the answers for all of it: made at the first
  need, or `answers` when given. Nested, the outer one's answers are used.
  """
  @spec once(t() | nil, (-> result)) :: result when result: term()
  def once(answers \\ nil, fun) when is_function(fun, 0) do
    case Process.get(__MODULE__) do
      nil ->
        Process.put(__MODULE__, answers || :unasked)

        try do
          fun.()
        after
          Process.delete(__MODULE__)
        end

      _outer ->
        fun.()
    end
  end

  @doc "`once/1`, but never with the answers of a pass this runs in: they are read again."
  @spec fresh((-> result)) :: result when result: term()
  def fresh(fun) when is_function(fun, 0) do
    outer = Process.delete(__MODULE__)

    try do
      once(fun)
    after
      if outer, do: Process.put(__MODULE__, outer)
    end
  end

  @doc "The answers of the pass this runs in (`once/1`), or a fresh read outside one."
  @spec current() :: t()
  def current do
    case Process.get(__MODULE__) do
      nil ->
        read()

      :unasked ->
        answers = read()
        Process.put(__MODULE__, answers)
        answers

      %__MODULE__{} = answers ->
        answers
    end
  end

  @doc "The adapter that has `kind`, or `nil`."
  @spec find(t(), String.t()) :: adapter() | nil
  def find(%__MODULE__{adapters: adapters}, kind), do: Enum.find(adapters, &(&1.kind == kind))

  @doc """
  Whether a plugin's list or an adapter's `kind/0` is missing, so that a kind
  nothing answers to may be its.
  """
  @spec unplaced?(t()) :: boolean()
  def unplaced?(%__MODULE__{unread: unread}), do: behind(unread) != nil

  # The worst of the missing lists and kinds in `unread`.
  defp behind(unread) do
    whys = for %{callback: callback, why: why} <- unread, callback in @placing, do: why

    cond do
      whys == [] -> nil
      :timed_out in whys -> :timed_out
      true -> :failed
    end
  end

  @doc "Whether `kind` is one an adapter may have."
  @spec usable_kind?(term()) :: boolean()
  def usable_kind?(kind), do: is_binary(kind) and kind =~ @usable_kind

  @doc """
  Runs each of `funs`, plugin code, in a process of its own, all at once
  under the deadline (#{@timeout_ms} ms), and answers in order.

  Exits are trapped there, so a helper the plugin linked can't take the
  reader down before it can say why: what the plugin then sees
  (`Task.await/2` exiting with the task's reason) says whether it was a
  timeout. One that waits for a dead helper for ever runs into the deadline.
  A plugin whose own wait for something ran out is `:timed_out` too.
  """
  @spec ask([(-> value)]) :: [answer(value)] when value: term()
  def ask([]), do: []

  def ask(funs) do
    # A plugin's label or help may go through its own gettext.
    locale = Gettext.get_locale(KilnCMSWeb.Gettext)

    funs
    |> Enum.map(fn fun ->
      fn ->
        Gettext.put_locale(locale)
        Gettext.put_locale(KilnCMSWeb.Gettext, locale)
        guarded(fun)
      end
    end)
    |> Registry.bounded_read(timeout())
    |> Enum.map(fn
      {:ok, answer} -> answer
      {:error, :timeout} -> :timed_out
      # Taken down from outside (`guarded/1` catches the rest): it never got
      # to say.
      {:error, {:crashed, _why}} -> :timed_out
    end)
  end

  @doc """
  An unread callback in the words of `mix kiln.plugins.doctor`, but for the
  message of what it raised, which is for that task alone: this is logged.
  """
  @spec describe(unread()) :: String.t()
  def describe(%{callback: callback, why: :timed_out}),
    do: "#{callback}/0 did not answer within #{timeout()} ms"

  def describe(%{callback: callback, why: {:failed, why}}), do: "#{callback}/0 #{why}"

  # The deadline, which only a test shortens.
  defp timeout, do: Keyword.get(config(), :callback_timeout_ms, @timeout_ms)

  defp config, do: Application.get_env(:kiln_cms, KilnCMS.Backups.Destination, [])

  defp guarded(fun) do
    Process.flag(:trap_exit, true)
    fun.()
  rescue
    error -> {:failed, "crashed (raised #{FetchError.crash(:error, error)})"}
  catch
    :exit, reason ->
      if own_timeout?(reason),
        do: :timed_out,
        else: {:failed, "crashed (#{FetchError.crash(:exit, reason)})"}

    :throw, value ->
      {:failed, "crashed (#{FetchError.crash(:throw, value)})"}
  end

  # Its own wait ran out before ours: `GenServer.call/3` and `Task.await/2`
  # exit with `{:timeout, call}`, and awaiting a task that did wraps it once
  # more each time.
  defp own_timeout?({:timeout, _call}), do: true
  defp own_timeout?({inner, _call}), do: own_timeout?(inner)
  defp own_timeout?(_reason), do: false

  ## The read

  defp read do
    # `:plugins`, like `:extra_adapters`, is set by tests only.
    plugins = Keyword.get(config(), :plugins, Kiln.Plugins.all())
    # Here, so loading them doesn't count against the deadline.
    Enum.each(plugins, &Code.ensure_loaded/1)

    lists =
      plugins
      |> Enum.map(fn plugin ->
        fn -> listed(Kiln.Plugins.backup_destinations_of(plugin)) end
      end)
      |> ask()
      |> then(&Enum.zip(plugins, &1))

    # `{:unread, plugin, why}` or `{:module, adapter}`, in registration order.
    sources =
      lists
      |> Enum.flat_map(fn
        {plugin, {:ok, modules}} -> Enum.map(modules, &source(plugin, &1))
        {plugin, why} -> [{:unread, plugin, why}]
      end)
      |> Enum.concat(Enum.map(Keyword.get(config(), :extra_adapters, []), &source(&1, &1)))
      |> Enum.uniq()

    answers = read_adapters(for {:module, module} <- sources, do: module)

    read = placed(sources, answers)
    Enum.each(read.unread, &log/1)
    read
  end

  # An entry that is no adapter may stand for one that would have had a kind.
  # `adapter?/1` also loads the module: `function_exported?/3` is false for an
  # adapter that isn't, and its `supports/0` would read as absent.
  defp source(plugin, module) do
    if KilnCMS.Backups.Destination.adapter?(module),
      do: {:module, module},
      else: {:unread, plugin, {:failed, "listed something that isn't a backup destination"}}
  end

  # `%{module => %{callback => answer}}`, every callback of every adapter in
  # a process of its own, so one that blocks costs only its own answer.
  defp read_adapters(modules) do
    asked =
      for module <- modules,
          callback <- [:kind, :label, :fields, :supports],
          do: {module, callback}

    asked
    |> Enum.map(fn {module, callback} -> fn -> callback(module, callback) end end)
    |> ask()
    |> Enum.zip_reduce(asked, %{}, fn answer, {module, callback}, read ->
      Map.update(read, module, %{callback => answer}, &Map.put(&1, callback, answer))
    end)
  end

  defp callback(module, :kind) do
    kind = module.kind()
    if usable_kind?(kind), do: {:ok, kind}, else: {:failed, "did not return a usable kind"}
  end

  defp callback(module, :label) do
    case module.label() do
      label when is_binary(label) and label != "" ->
        if String.valid?(label), do: {:ok, label}, else: {:failed, "did not return text"}

      _other ->
        {:failed, "did not return text"}
    end
  end

  defp callback(module, :fields) do
    case Fields.of(module) do
      {:ok, fields} -> {:ok, fields}
      {:error, _message} -> {:failed, "did not return a list of fields"}
    end
  end

  defp callback(module, :supports) do
    if function_exported?(module, :supports, 0),
      do: listed(module.supports()),
      else: {:ok, []}
  end

  defp listed(list) when is_list(list) do
    if List.improper?(list), do: {:failed, "did not return a list"}, else: {:ok, list}
  end

  defp listed(_other), do: {:failed, "did not return a list"}

  # The first module of a kind keeps it, and Kiln's own kinds are nobody
  # else's.
  defp placed(sources, answers) do
    core = KilnCMS.Backups.Destination.core_kinds()

    {adapters, unread} = Enum.reduce(sources, {[], []}, &place(&1, &2, answers, core))

    %__MODULE__{adapters: Enum.reverse(adapters), unread: Enum.reverse(unread)}
  end

  defp place({:unread, plugin, why}, {adapters, unread}, _answers, _core),
    do: {adapters, [%{module: plugin, callback: :backup_destinations, why: why} | unread]}

  defp place({:module, module}, {adapters, unread}, answers, core) do
    with %{kind: {:ok, kind}} = answered <- answers[module],
         false <- kind in core or Enum.any?(adapters, &(&1.kind == kind)) do
      adapter = Map.merge(answered, %{module: module, kind: kind, behind: behind(unread)})
      {[adapter | adapters], unread_of(module, answered) ++ unread}
    else
      true -> {adapters, unread}
      %{kind: why} -> {adapters, [%{module: module, callback: :kind, why: why} | unread]}
    end
  end

  defp unread_of(module, answered) do
    for callback <- [:supports, :fields, :label],
        why = answered[callback],
        not match?({:ok, _value}, why),
        do: %{module: module, callback: callback, why: why}
  end

  # Once per callback and kind of failure per node: every page and every backup
  # reads again.
  defp log(%{module: module, callback: callback, why: why} = unread) do
    how = if why == :timed_out, do: :timed_out, else: :failed

    Registry.once({:backup_destination_unread, module, callback, how}, fn ->
      "Backups: #{inspect(module)}: #{describe(unread)}; nothing is pruned, saved or sent " <>
        "on a missing answer that decides it. Logged once per node."
    end)
  end
end
