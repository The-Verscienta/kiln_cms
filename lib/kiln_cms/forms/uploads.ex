defmodule KilnCMS.Forms.Uploads do
  @moduledoc """
  The file a visitor sends with a form (#2263): whether a site can take one
  at all, what one field and one submission may carry, and the path each
  file takes from the request into private storage.

  A `:file` field takes **one** file, of the types and size
  `KilnCMS.Forms.Files` accepts (#{div(KilnCMS.Forms.Files.max_bytes(), 1_000_000)} MB). All the
  files of one submission together stay under 8 MB, which is also what the
  endpoint reads of a request before it answers 413.

  ## On or off

  Uploads are **on** for a form only when all of this holds, and off
  otherwise (`available_for?/1`, `form_off_reason/1`):

    * a malware scanner is set up (`KilnCMS.AntiVirus.configured?/0`);
    * the server can remove a PDF's metadata (`KilnCMS.DocumentProcessor.available?/0`);
    * the store the site's uploads go to has private storage;
    * the form is held to a human check a visitor can complete
      (`human_check_enforced?/1`): it asks for one, the operator has not
      turned the check off for forms, and a provider is set up and usable.

  The first three are the site's (`available?/1`, `off_reason/1`); the last
  is the form's. A file is read only after a **passed** check, so a form
  with none takes none: nothing a script sends reaches the scanner, the
  store or the byte budget.

  While they are off a form with a **required** file field is closed
  (`KilnCMS.Forms.Availability.uploads_status/1`) and an optional file field
  is not drawn; a file sent for it anyway (a page drawn before) is refused.
  A scanner that is set up but does not answer leaves uploads on: each
  submission then hears "try again later", and no cached page changes.

  ## Only HTML forms

  The JSON route (`POST /api/forms/:slug`) takes no file. It refuses a form
  with a required file field, and a file sent for an optional one.

  ## The order

  `KilnCMS.Forms.submit/3` only *looks* at an upload while it checks the other
  fields (`candidate/1`: is it one file, is it empty, is it over the size).
  Nothing reads a file's bytes until every cheap refusal has had its turn: the
  schedule, the honeypot, every other field, the sizes, human verification and
  the byte budget (`KilnCMS.Forms.UploadBudget`). Then `accept_all/1` checks
  and scans **every** file before `store_all/2` stores the first, so a refused
  second file leaves no first one behind.

  No file name and no storage key is logged from here.
  """

  alias KilnCMS.AntiVirus
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.CMS.FormFile
  alias KilnCMS.DocumentProcessor
  alias KilnCMS.Forms.Files
  alias KilnCMS.Forms.Logic
  alias KilnCMS.Storage

  require Logger

  @max_total_bytes 8_000_000

  @typedoc "Why a site can't take files."
  @type off_reason :: :no_scanner | :no_pdf_tool | :no_private_storage

  @typedoc "Why a form can't take files: its site's reason, or its own."
  @type form_off_reason :: off_reason() | :no_human_check

  @typedoc "A file field's upload that passed the cheap checks: `{field name, upload, bytes}`."
  @type candidate :: {String.t(), Plug.Upload.t(), pos_integer()}

  @doc "The largest single file, in bytes."
  @spec max_bytes() :: pos_integer()
  defdelegate max_bytes, to: Files

  @doc "The most all the files of one submission may weigh together, in bytes."
  @spec max_total_bytes() :: pos_integer()
  def max_total_bytes, do: @max_total_bytes

  @doc "The value of a file input's `accept`: every extension a file may have."
  @spec accept_attribute() :: String.t()
  def accept_attribute, do: Enum.join(Files.extensions(), ",")

  @doc "Whether `field` is a file field."
  @spec file_field?(map()) :: boolean()
  def file_field?(%{field_type: :file}), do: true
  def file_field?(_field), do: false

  @doc "The file fields among `form`'s fields (loaded), in form order."
  @spec file_fields(map()) :: [map()]
  def file_fields(%{fields: fields}) when is_list(fields),
    do: fields |> Logic.input_fields() |> Enum.filter(&file_field?/1)

  def file_fields(_form), do: []

  @doc "Whether `form` (fields loaded) has a file field that must be filled."
  @spec required_file_field?(map()) :: boolean()
  def required_file_field?(form), do: Enum.any?(file_fields(form), &(&1.required == true))

  @doc "Whether the site `org_id` can take files now. See the moduledoc."
  @spec available?(Ash.UUID.t() | nil) :: boolean()
  def available?(org_id), do: is_nil(off_reason(org_id))

  @doc """
  Why the site `org_id` can't take files, or `nil` when it can. The first
  reason that applies, in the order an operator would fix them.
  """
  @spec off_reason(Ash.UUID.t() | nil) :: off_reason() | nil
  def off_reason(org_id) do
    cond do
      not AntiVirus.configured?() -> :no_scanner
      not DocumentProcessor.available?() -> :no_pdf_tool
      not private_storage?(org_id) -> :no_private_storage
      true -> nil
    end
  end

  @doc "Whether `form` can take files now. See the moduledoc."
  @spec available_for?(map()) :: boolean()
  def available_for?(form), do: is_nil(form_off_reason(form))

  @doc """
  Why `form` can't take files, or `nil` when it can: its site's reason
  (`off_reason/1`) first, then `:no_human_check`.
  """
  @spec form_off_reason(map()) :: form_off_reason() | nil
  def form_off_reason(form) do
    case off_reason(Map.get(form, :org_id)) do
      nil -> if human_check_enforced?(form), do: nil, else: :no_human_check
      reason -> reason
    end
  end

  @doc """
  Whether `form` is held to a human check a visitor can complete: it asks
  for one (`challenge: :always`) and its site's configuration can draw the
  widget (`KilnCMS.Challenge.forms_available?/1`). False while the operator
  has the check off for forms, while no provider is set up, and while the
  site's own settings can't be used: there is then no check to pass.
  """
  @spec human_check_enforced?(map()) :: boolean()
  def human_check_enforced?(%{challenge: :always} = form),
    do: Challenge.forms_available?(SiteSettings.for_form(form))

  def human_check_enforced?(_form), do: false

  # A site whose own store is set but can't be used has nowhere to put a file.
  defp private_storage?(org_id) do
    case Storage.upload_target(org_id) do
      {:ok, target} -> Storage.private_available?(target)
      {:error, _reason} -> false
    end
  end

  # ── Looking at an upload ───────────────────────────────────────────────────

  @doc """
  What was sent for a file field, without reading it:

    * `:blank` - nothing: no part, or the empty one a browser sends for an
      untouched input;
    * `{:ok, upload, bytes}` - one file, with its real size on disk (never the
      size the request declared), within the per-file limit;
    * `{:error, message}` - a short English refusal, as `KilnCMS.Forms.submit/3`
      reports them: a file that is empty, too large or of no accepted type (by
      its first bytes), more than one file, or something that is no file at
      all (text, a map: only a `Plug.Upload` the multipart parser made is one).
  """
  @spec candidate(term()) :: :blank | {:ok, Plug.Upload.t(), pos_integer()} | {:error, String.t()}
  def candidate(nil), do: :blank

  def candidate(value) when is_binary(value),
    do: if(String.trim(value) == "", do: :blank, else: {:error, "must be a file"})

  def candidate(%Plug.Upload{path: path} = upload) when is_binary(path) do
    # The server's own temporary file, never a path from the request.
    # sobelow_skip ["Traversal.FileModule"]
    max = max_bytes()

    case File.stat(path) do
      {:ok, %{type: :regular, size: 0}} -> {:error, "is empty"}
      {:ok, %{type: :regular, size: size}} when size <= max -> sniffed(upload, size)
      {:ok, %{type: :regular}} -> {:error, too_large_message()}
      _unreadable -> {:error, refusal_message(:unreadable)}
    end
  end

  def candidate(list) when is_list(list) do
    case Enum.reject(list, &(candidate(&1) == :blank)) do
      [] -> :blank
      [one] -> candidate(one)
      _several -> {:error, "takes one file only"}
    end
  end

  def candidate(_other), do: {:error, "must be a file"}

  # The type by its first bytes, before the file costs anyone anything: bytes
  # that are no accepted type are never charged to a budget or scanned.
  defp sniffed(upload, size) do
    case Files.precheck(upload.path) do
      :ok -> {:ok, upload, size}
      {:error, refusal} -> {:error, refusal_message(refusal)}
    end
  end

  @doc "The refusal for a single file over the limit."
  @spec too_large_message() :: String.t()
  def too_large_message, do: "is too large"

  @doc "Whether `candidates` together are within the submission's limit."
  @spec within_total?([candidate()]) :: boolean()
  def within_total?(candidates), do: total_bytes(candidates) <= @max_total_bytes

  @doc "The real size of `candidates` together, in bytes."
  @spec total_bytes([candidate()]) :: non_neg_integer()
  def total_bytes(candidates),
    do: Enum.reduce(candidates, 0, fn {_name, _upload, bytes}, sum -> sum + bytes end)

  # ── Checking and storing ───────────────────────────────────────────────────

  @doc """
  Checks, scans and strips every candidate (`KilnCMS.Forms.Files.accept/2`):
  `{:ok, [{field name, accepted}]}`, or `{:error, %{field name => message}}`
  with every refused field. Nothing is stored here.
  """
  @spec accept_all([candidate()]) ::
          {:ok, [{String.t(), Files.Accepted.t()}]} | {:error, %{String.t() => String.t()}}
  def accept_all(candidates) do
    {accepted, errors} =
      Enum.reduce(candidates, {[], %{}}, fn {name, upload, _bytes}, {accepted, errors} ->
        case Files.accept(upload.path, filename(upload)) do
          {:ok, file} ->
            report(:accepted)
            {[{name, file} | accepted], errors}

          {:error, refusal} ->
            report(result(refusal))
            {accepted, Map.put(errors, name, refusal_message(refusal))}
        end
      end)

    if errors == %{}, do: {:ok, Enum.reverse(accepted)}, else: {:error, errors}
  end

  # A browser may send no name, or one that is not text.
  defp filename(%Plug.Upload{filename: name}) when is_binary(name), do: name
  defp filename(_upload), do: ""

  @doc """
  Stores every accepted file for `form` (`KilnCMS.Forms.Files.store/3`):
  `{:ok, [row]}`, each not yet attached to an entry, or `{:error, %{field name
  => message}}`. Files stored before a failure are given up at once
  (`KilnCMS.Forms.Files.release/1`).
  """
  @spec store_all([{String.t(), Files.Accepted.t()}], map()) ::
          {:ok, [FormFile.t()]} | {:error, %{String.t() => String.t()}}
  def store_all(accepted, form) do
    Enum.reduce_while(accepted, {:ok, []}, fn {name, file}, {:ok, stored} ->
      case Files.store(file, form, name) do
        {:ok, row} ->
          {:cont, {:ok, [row | stored]}}

        {:error, reason} ->
          # Never the reason itself: a store's answer can name the key.
          Logger.warning(
            "form #{form.id}: a visitor's file could not be stored (#{store_error(reason)})"
          )

          report(:not_stored)
          Files.release(stored)
          {:halt, {:error, %{name => later_message()}}}
      end
    end)
    |> case do
      {:ok, stored} -> {:ok, Enum.reverse(stored)}
      error -> error
    end
  end

  defp store_error(reason) when is_atom(reason), do: inspect(reason)
  defp store_error({kind, _detail}) when is_atom(kind), do: inspect(kind)
  defp store_error(%module{}), do: inspect(module)
  defp store_error(_other), do: "an error"

  @doc """
  The short English refusal for a `t:KilnCMS.Forms.Files.refusal/0`. A file the
  scanner refused reads exactly like a damaged one: the answer must not tell a
  sender what this server's scanner knows.
  """
  @spec refusal_message(Files.refusal()) :: String.t()
  def refusal_message(:empty), do: "is empty"
  def refusal_message(:too_large), do: too_large_message()
  def refusal_message(:unsupported_type), do: "is not a type of file this form takes"
  def refusal_message(:macros), do: "has macros, which are not accepted"

  def refusal_message(reason) when reason in [:encrypted, :restricted],
    do: "is protected by a password or restricted"

  def refusal_message(reason) when reason in [:infected, :unreadable],
    do: "could not be accepted, it may be damaged or unsafe"

  def refusal_message(:strip_unavailable), do: later_message()
  def refusal_message({:not_scanned, _reason}), do: later_message()

  @doc "The refusal for a file that could not be checked or stored right now."
  @spec later_message() :: String.t()
  def later_message, do: "could not be checked right now, try again later"

  defp result({:not_scanned, _reason}), do: :not_scanned
  defp result(refusal), do: refusal

  # No name, no size, no site: only how it ended.
  defp report(result),
    do: :telemetry.execute([:kiln_cms, :forms, :upload], %{count: 1}, %{result: result})
end
