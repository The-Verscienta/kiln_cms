defmodule KilnCMS.Forms.Files do
  @moduledoc """
  Files a visitor attaches to a form entry: checking one, storing it, and
  letting go of it (part of #2263). The row is `KilnCMS.CMS.FormFile`.

  `KilnCMS.Forms.Uploads` and `KilnCMS.Forms.submit/3` call these for a form's
  file fields (`:file`), in this order:

      {:ok, accepted} = Files.accept(upload.path, upload.filename)
      {:ok, file} = Files.store(accepted, form, "cv")
      # then, in the transaction that stores the entry:
      {:ok, _files} = Files.attach([file], submission)

  ## What is accepted

  PDF, Word (`.docx`), Excel (`.xlsx`), PowerPoint (`.pptx`), JPEG, PNG, GIF and
  WebP, up to 5 MB, told by the file's bytes and never by its name or what the
  browser said. `accept/2` then, in this order, so that nothing but Elixir reads
  a file before the malware scanner has:

    1. refuses an Office file with macros, an encrypted one, and the old
       `.doc`, `.xls` and `.ppt` (`KilnCMS.Forms.Files.OfficePackage`);
    2. scans a PDF or an image as it came (`KilnCMS.AntiVirus`);
    3. removes its metadata, and refuses the file if that fails. Author and
       company names in Office files are **not** removed: nothing here can;
    4. scans the very bytes that will be stored. `store/3` stores those or
       nothing: it compares their SHA-256.

  Everything fails closed: no scanner, a busy or broken one, or no `qpdf` for a
  PDF each refuse the file.

  ## No file without a row, no row without an end

  `store/3` writes the row first, so a crash leaves a row that names a file that
  may not be there, never a file nobody knows about. A row that is not attached
  within the hour is deleted with its file, and so is one whose entry is gone:
  see `KilnCMS.CMS.FormFile` and `KilnCMS.Forms.FileSweepWorker`.

  No file name and no storage key is ever logged from here.
  """

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.{AntiVirus, CMS, DocumentProcessor, ImageProcessor, Repo, Storage}
  alias KilnCMS.CMS.{FormFile, FormSubmission}
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Files.OfficePackage
  alias KilnCMS.Forms.FileSweepWorker
  alias KilnCMS.Storage.Marker

  @max_bytes 5_000_000
  # Removing the metadata writes the file anew, and a PNG or GIF can come out
  # larger. Its sender kept to the limit.
  @max_stored_bytes 10_000_000
  @max_filename 255

  # Marks these files in a store, where only their rows say what they are. After
  # an older database is restored, files stored since have no row, and only an
  # operator can find them.
  @key_prefix "form-"

  # Every extension a visitor's name may keep, by the canonical one.
  @extensions %{
    ".pdf" => [".pdf"],
    ".docx" => [".docx"],
    ".xlsx" => [".xlsx"],
    ".pptx" => [".pptx"],
    ".jpg" => [".jpg", ".jpeg"],
    ".png" => [".png"],
    ".gif" => [".gif"],
    ".webp" => [".webp"]
  }

  defmodule Accepted do
    @moduledoc """
    A file `KilnCMS.Forms.Files.accept/2` let through. `path` is a temporary
    copy that belongs to the process that called it and goes when that ends.
    """
    @enforce_keys [:path, :filename, :content_type, :ext, :byte_size, :sha256, :scanned_at]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            path: Path.t(),
            filename: String.t(),
            content_type: String.t(),
            ext: String.t(),
            byte_size: pos_integer(),
            sha256: String.t(),
            scanned_at: DateTime.t()
          }
  end

  @typedoc """
  Why a file was refused. `:encrypted` needs a password to open; `:restricted`
  is a PDF that opens without one but limits what may be done with it.
  `:unreadable` is a file whose metadata could not be removed (a damaged one,
  mostly); `:strip_unavailable`, a server that can't remove a PDF's; `{:not_scanned, reason}`, a scanner that gave no answer
  (`t:KilnCMS.AntiVirus.reason/0`).
  """
  @type refusal ::
          :empty
          | :too_large
          | :unsupported_type
          | :macros
          | :encrypted
          | :restricted
          | :infected
          | :unreadable
          | :strip_unavailable
          | {:not_scanned, AntiVirus.reason()}

  @doc "The largest file accepted, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "Every extension an accepted file may have, as a file input's `accept` lists them."
  @spec extensions() :: [String.t()]
  def extensions, do: @extensions |> Map.values() |> List.flatten() |> Enum.sort()

  # ── Checking ───────────────────────────────────────────────────────────────

  @doc """
  Checks the uploaded file at `path`, which its visitor called `filename`. See
  the moduledoc. The file at `path` is left as it is.
  """
  @spec accept(Path.t(), String.t()) :: {:ok, Accepted.t()} | {:error, refusal()}
  def accept(path, filename) when is_binary(path) and is_binary(filename) do
    with {:ok, _size} <- size(path, @max_bytes),
         {:ok, type} <- type(path),
         {:ok, copy, ext} <- checked_copy(path, type),
         {:ok, size} <- size(copy, @max_stored_bytes),
         {:ok, sha256} <- sha256(copy),
         :ok <- scan(copy) do
      {:ok,
       %Accepted{
         path: copy,
         filename: clean_filename(filename, ext),
         content_type: MIME.from_path("file" <> ext),
         ext: ext,
         byte_size: size,
         sha256: sha256,
         scanned_at: DateTime.utc_now()
       }}
    end
  end

  # `path` is the server's own temporary file, here and below, never user input.
  # sobelow_skip ["Traversal.FileModule"]
  @doc """
  Whether the file at `path` could be accepted at all, from its size and its
  first bytes alone: `:ok`, or the refusal `accept/2` would give. Reads twelve
  bytes, so it costs nothing to ask before anything is charged or scanned.
  """
  @spec precheck(Path.t()) ::
          :ok | {:error, :empty | :too_large | :unsupported_type | :unreadable}
  def precheck(path) when is_binary(path) do
    with {:ok, _size} <- size(path, @max_bytes),
         {:ok, _type} <- type(path),
         do: :ok
  end

  defp size(path, max) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: 0}} -> {:error, :empty}
      {:ok, %{type: :regular, size: size}} when size <= max -> {:ok, size}
      {:ok, %{type: :regular}} -> {:error, :too_large}
      _unreadable -> {:error, :unreadable}
    end
  end

  # By its first bytes. OLE2 (`.doc`, `.xls`, `.ppt`, and every Office file with
  # a password) is not among them.
  # sobelow_skip ["Traversal.FileModule"]
  defp type(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 12)) do
      {:ok, <<"%PDF-", _rest::binary>>} -> {:ok, ".pdf"}
      {:ok, <<0xFF, 0xD8, 0xFF, _rest::binary>>} -> {:ok, ".jpg"}
      {:ok, <<0x89, "PNG\r\n", 0x1A, "\n", _rest::binary>>} -> {:ok, ".png"}
      {:ok, <<"GIF8", _rest::binary>>} -> {:ok, ".gif"}
      {:ok, <<"RIFF", _size::32, "WEBP">>} -> {:ok, ".webp"}
      {:ok, <<"PK", 3, 4, _rest::binary>>} -> {:ok, :office}
      _other -> {:error, :unsupported_type}
    end
  end

  # A copy of the file as it will be stored.
  # sobelow_skip ["Traversal.FileModule"]
  defp checked_copy(path, :office) do
    with {:ok, bytes} <- readable(File.read(path)),
         {:ok, ext} <- OfficePackage.check(bytes),
         {:ok, copy} <- temp_file(),
         :ok <- readable(File.write(copy, bytes)) do
      {:ok, copy, ext}
    end
  end

  defp checked_copy(path, ext) do
    with :ok <- scan(path),
         {:ok, stripped} <- strip(path, ext),
         {:ok, copy} <- keep(stripped) do
      {:ok, copy, ext}
    end
  end

  # Moved to a file that is removed even if this process is killed.
  # sobelow_skip ["Traversal.FileModule"]
  defp keep(stripped) do
    with {:ok, copy} <- temp_file(),
         :ok <- readable(File.cp(stripped, copy)) do
      {:ok, copy}
    end
  after
    File.rm(stripped)
  end

  defp strip(path, ".pdf") do
    case DocumentProcessor.strip_metadata(path, strict: true) do
      {:ok, stripped} -> {:ok, stripped}
      {:error, reason} when reason in [:encrypted, :restricted] -> {:error, reason}
      {:error, :unavailable} -> {:error, :strip_unavailable}
      {:error, _reason} -> {:error, :unreadable}
    end
  end

  defp strip(path, ext) do
    with {:ok, %{ext: ^ext}} <- ImageProcessor.validate_upload(path),
         {:ok, stripped} <- ImageProcessor.strip_metadata(path, ext, autorotate: true) do
      {:ok, stripped}
    else
      _failed -> {:error, :unreadable}
    end
  end

  defp scan(path) do
    case AntiVirus.scan(path) do
      :clean -> :ok
      {:infected, _name} -> {:error, :infected}
      {:error, reason} -> {:error, {:not_scanned, reason}}
    end
  end

  defp temp_file do
    case Plug.Upload.random_file("kiln-form-file") do
      {:ok, path} -> {:ok, path}
      _no_tmp -> {:error, :unreadable}
    end
  end

  defp readable({:error, _posix}), do: {:error, :unreadable}
  defp readable(result), do: result

  # sobelow_skip ["Traversal.FileModule"]
  defp sha256(path) do
    with {:ok, bytes} <- readable(File.read(path)),
         do: {:ok, :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)}
  end

  @doc """
  A visitor's name for a file, made safe to store and show: the last part of a
  path, without control or invisible characters (which can make `exe.pdf` read
  otherwise), at most #{@max_filename} characters, and ending in an extension of
  the file's real type `ext`, which is added when it doesn't.
  """
  @spec clean_filename(String.t(), String.t()) :: String.t()
  def clean_filename(filename, ext) when is_map_key(@extensions, ext) do
    name =
      filename
      |> String.replace_invalid("")
      |> String.split(["/", "\\"])
      |> List.last()
      |> String.replace(~r/\p{C}|\p{Zl}|\p{Zp}/u, "")
      |> String.trim()
      |> String.trim_leading(".")

    given = Path.extname(name)

    {stem, ext} =
      if String.downcase(given) in @extensions[ext],
        do: {String.replace_suffix(name, given, ""), given},
        else: {name, ext}

    # Code points: a "character" to `String.length/1` has no upper size.
    stem =
      stem
      |> String.codepoints()
      |> Enum.take(@max_filename - String.length(ext))
      |> Enum.join()
      |> String.trim()

    if(stem == "", do: "file", else: stem) <> ext
  end

  # ── Storing ────────────────────────────────────────────────────────────────

  @doc """
  Stores an accepted file privately, for the field `field_name` of `form`: in the
  site's own store if it has one, else the operator's. Returns its row, not yet
  attached to an entry.

  Not inside a transaction, which would take the row back with it and leave the
  file: `{:error, :in_transaction}`. After any other error the sweep removes
  what was left.
  """
  @spec store(Accepted.t(), CMS.Form.t(), String.t()) ::
          {:ok, FormFile.t()}
          | {:error, :in_transaction | :changed | :no_private_storage | term()}
  def store(%Accepted{} = accepted, form, field_name) when is_binary(field_name) do
    with :ok <- outside_transaction(),
         :ok <- unchanged(accepted),
         {:ok, target} <- Storage.upload_target(form.org_id),
         :ok <- private(target),
         {:ok, file} <- register(accepted, form, field_name, target),
         {:ok, _key} <- Storage.store_private(file.storage_key, accepted.path, target) do
      # So that the sweep can tell this store from another (`Marker`).
      Marker.seen(file)
      CMS.mark_form_file_stored(file, actor: Forms.system(), tenant: form.org_id)
    end
  end

  defp outside_transaction,
    do: if(Repo.in_transaction?(), do: {:error, :in_transaction}, else: :ok)

  defp unchanged(accepted) do
    if sha256(accepted.path) == {:ok, accepted.sha256}, do: :ok, else: {:error, :changed}
  end

  defp private(target),
    do: if(Storage.private_available?(target), do: :ok, else: {:error, :no_private_storage})

  defp register(accepted, form, field_name, target) do
    CMS.register_form_file(
      %{
        form_id: form.id,
        field_name: field_name,
        filename: accepted.filename,
        content_type: accepted.content_type,
        byte_size: accepted.byte_size,
        sha256: accepted.sha256,
        storage_key: @key_prefix <> Storage.generate_key_with_ext(accepted.ext),
        storage_profile_id: Storage.profile_id(target),
        scanned_at: accepted.scanned_at
      },
      actor: Forms.system(),
      tenant: form.org_id
    )
  end

  @doc """
  Links `files` to the entry they came with: all of them, or none and an error.
  Call it in the transaction that stores the entry, and roll that back on an
  error, or the entry names a file it doesn't have.
  """
  @spec attach([FormFile.t()], FormSubmission.t()) :: {:ok, [FormFile.t()]} | {:error, term()}
  def attach(files, %FormSubmission{} = submission) when is_list(files) do
    Repo.transaction(fn -> Enum.map(files, &attach_one(&1, submission)) end)
  end

  defp attach_one(file, submission) do
    case CMS.attach_form_file(file, submission.form_id, submission.id,
           actor: Forms.system(),
           tenant: submission.org_id
         ) do
      {:ok, attached} -> attached
      {:error, error} -> Repo.rollback(error)
    end
  end

  # ── Letting go ─────────────────────────────────────────────────────────────

  @doc """
  Gives up stored `files` whose entry was refused: each becomes due for the
  sweep now instead of in an hour, and a sweep is queued. Never raises: a row
  it can't mark is still deleted after the hour.
  """
  @spec release([FormFile.t()]) :: :ok
  def release([]), do: :ok

  def release([%FormFile{org_id: org_id} | _] = files) do
    for file <- files,
        do: CMS.release_form_file(file, actor: Forms.system(), tenant: org_id)

    # A minute on, and one job for the minute: refusals come in bursts, and
    # this must not queue a job for each.
    %{org_id: org_id, released: true}
    |> FileSweepWorker.new(
      schedule_in: 60,
      unique: [period: 60, keys: [:org_id, :released], states: :scheduled]
    )
    |> Oban.insert()

    :ok
  rescue
    _error -> :ok
  end

  @doc """
  Queues the sweep for the site `org_id` if deleting entries has left files
  behind. Called in the transaction that deleted them, so that the job and the
  deletion commit together, and the job finds the rows.

  The hourly sweep finds them too. This is so that an erasure doesn't wait for
  it.
  """
  @spec sweep_released(Ash.UUID.t()) :: :ok
  def sweep_released(org_id) when is_binary(org_id) do
    # A claimed row has had its job, and waits for a store that failed.
    released =
      from(f in "form_files",
        where:
          f.org_id == type(^org_id, Ecto.UUID) and is_nil(f.form_submission_id) and
            not is_nil(f.attached_at) and is_nil(f.sweep_claimed_at)
      )

    if Repo.exists?(released),
      do: Oban.insert!(FileSweepWorker.new(%{org_id: org_id, released: true}))

    :ok
  end
end
