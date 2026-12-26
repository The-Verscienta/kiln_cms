defmodule KilnCMS.FormUploadCase do
  @moduledoc """
  What a test of form file uploads (#2263) needs: a malware scanner that
  answers what the test says (`KilnCMS.AntiVirusStub`), a private store in the
  test's own directory, human verification on (`KilnCMS.ChallengeFixtures`,
  whose fake provider passes the token `"pass"`), and files to send.

  A form takes a file only when it is held to a human check, so `form_with/2`
  gives a form with a file field `challenge: :always` unless told otherwise,
  and `checked/1` adds a passing token to a submission's params.

      use KilnCMS.DataCase, async: false
      import KilnCMS.FormUploadCase
      @moduletag :tmp_dir
      setup :uploads_on

  Not `async`: the scanner, the store and the PDF tool's cached answer are
  VM-global.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias KilnCMS.CMS
  alias KilnCMS.Storage.Local

  @doc "A setup: uploads are on, with a scanner that finds every file clean."
  def uploads_on(%{tmp_dir: tmp}) do
    keys = [KilnCMS.AntiVirus, Local, KilnCMSWeb.RateLimit]
    previous = for key <- keys, do: {key, Application.fetch_env(:kiln_cms, key)}
    pdf_tool = :persistent_term.get({KilnCMS.DocumentProcessor, :available?}, :unknown)

    scanner(:clean)
    pdf_tool(true)
    KilnCMS.ChallengeFixtures.enable!()
    private = Path.join(tmp, "private")
    File.mkdir_p!(private)

    Application.put_env(:kiln_cms, Local,
      root: Path.join(tmp, "public"),
      private_root: private,
      base_url: "/uploads"
    )

    on_exit(fn ->
      Enum.each(previous, &restore_env/1)

      case pdf_tool do
        :unknown -> KilnCMS.DocumentProcessor.reset_available_cache()
        known -> pdf_tool(known)
      end
    end)

    %{private: private}
  end

  defp restore_env({key, {:ok, value}}), do: Application.put_env(:kiln_cms, key, value)
  defp restore_env({key, :error}), do: Application.delete_env(:kiln_cms, key)

  @doc "Sets what the scanner answers: a result, or a function of the path."
  def scanner(scan) do
    Application.put_env(:kiln_cms, KilnCMS.AntiVirus,
      adapter: KilnCMS.AntiVirusStub,
      host: "stub",
      scan: scan
    )
  end

  @doc "A scanner that tells the test process about every file it is shown."
  def recording_scanner(result \\ :clean) do
    test = self()

    scanner(fn path ->
      send(test, {:scanned, path})
      result
    end)
  end

  @doc "No scanner is set up at all."
  def no_scanner, do: Application.delete_env(:kiln_cms, KilnCMS.AntiVirus)

  @doc "Whether the server says it can clean a PDF."
  def pdf_tool(available?),
    do: :persistent_term.put({KilnCMS.DocumentProcessor, :available?}, available?)

  @doc "A `Plug.Upload` of `bytes`, as the multipart parser would hand it over."
  def upload(%{tmp_dir: tmp}, bytes, filename \\ "cv.docx") do
    path = Path.join(tmp, "upload-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    %Plug.Upload{path: path, filename: filename, content_type: "application/octet-stream"}
  end

  @doc "A small Word file."
  def docx, do: KilnCMS.OfficeFixtures.office(".docx")

  @doc """
  A valid Word file of exactly `size` bytes: a part of random bytes pads it.
  The archive's own overhead moves with the padding's length, so the padding
  is adjusted until the size is met.
  """
  def docx(size) do
    Enum.reduce_while(1..8, size - 2_000, fn _try, pad ->
      bytes =
        KilnCMS.OfficeFixtures.office(".docx", [{"word/pad.bin", :crypto.strong_rand_bytes(pad)}])

      case size - byte_size(bytes) do
        0 -> {:halt, bytes}
        off -> {:cont, pad + off}
      end
    end)
    |> case do
      bytes when is_binary(bytes) -> bytes
      _pad -> raise "could not build a Word file of #{size} bytes"
    end
  end

  @doc "A form with the fields given (maps for `CMS.create_form_field!/2`), loaded."
  def form_with(fields, attrs \\ %{}) do
    challenge = if Enum.any?(fields, &(&1[:field_type] == :file)), do: :always, else: :off

    form =
      CMS.create_form!(
        Map.merge(
          %{
            name: "Jobs",
            slug: "up-#{System.unique_integer([:positive])}",
            active: true,
            challenge: challenge
          },
          attrs
        ),
        authorize?: false
      )

    fields
    |> Enum.with_index()
    |> Enum.each(fn {field, position} ->
      CMS.create_form_field!(
        Map.merge(%{form_id: form.id, position: position, label: field.name}, field),
        authorize?: false
      )
    end)

    KilnCMS.Forms.get_active(form.slug, form.org_id)
  end

  @doc """
  `params` with a human-check token that passes, unless they carry one
  already (`""` is no token).
  """
  def checked(params), do: Map.put_new(params, KilnCMS.Forms.challenge_field(), "pass")

  @doc "A file field's attributes."
  def file_field(name \\ "cv", attrs \\ %{}),
    do: Map.merge(%{name: name, field_type: :file, required: true}, attrs)

  @doc "Every `KilnCMS.CMS.FormFile` row."
  def file_rows, do: KilnCMS.CMS.list_form_files!(authorize?: false)
end
