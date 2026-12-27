defmodule KilnCMS.Forms.FilesTest do
  @moduledoc """
  Checking, storing and attaching a visitor's file (part of #2263). The scanner
  is `KilnCMS.AntiVirusStub`; the operator's store is the Local adapter in a
  directory of the test's own.
  """
  # async: false: the scanner and the storage adapter are VM-global.
  use KilnCMS.DataCase, async: false

  import KilnCMS.OfficeFixtures, only: [office: 1, office: 2]

  alias KilnCMS.{CMS, PdfFixtures, Repo}
  alias KilnCMS.CMS.FormFile
  alias KilnCMS.Forms.Files
  alias KilnCMS.Storage.Local
  alias KilnCMS.Test.HookedStorage

  @moduletag :capture_log
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    keys = [KilnCMS.AntiVirus, Local]
    previous = for key <- keys, do: {key, Application.fetch_env(:kiln_cms, key)}
    scanner(:clean)
    private = Path.join(tmp, "private")
    File.mkdir_p!(private)

    Application.put_env(:kiln_cms, Local,
      root: Path.join(tmp, "public"),
      private_root: private,
      base_url: "/uploads"
    )

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:kiln_cms, key, value)
          :error -> Application.delete_env(:kiln_cms, key)
        end
      end
    end)

    %{private: private}
  end

  defp scanner(scan) do
    Application.put_env(:kiln_cms, KilnCMS.AntiVirus,
      adapter: KilnCMS.AntiVirusStub,
      host: "stub",
      scan: scan
    )
  end

  defp file!(%{tmp_dir: tmp}, bytes) do
    path = Path.join(tmp, "upload-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    path
  end

  defp accept(ctx, bytes, name \\ "cv.pdf"), do: ctx |> file!(bytes) |> Files.accept(name)

  # A photo 40 wide and 20 high whose metadata says to turn it.
  defp photo(%{tmp_dir: tmp}) do
    path = Path.join(tmp, "photo-#{System.unique_integer([:positive])}.jpg")
    {:ok, image} = Image.new(40, 20, color: :red)

    {:ok, image} =
      Vix.Vips.Image.mutate(image, fn image ->
        :ok = Vix.Vips.MutableImage.set(image, "orientation", :gint, 6)
        :ok = Vix.Vips.MutableImage.set(image, "exif-ifd0-Artist", :gchararray, "Jane Secret")
      end)

    {:ok, _image} = Image.write(image, path)
    File.read!(path)
  end

  defp form!(attrs \\ %{}) do
    CMS.create_form!(
      Map.merge(%{name: "Jobs", slug: "ff-#{System.unique_integer([:positive])}"}, attrs),
      authorize?: false
    )
  end

  defp entry!(form),
    do: CMS.create_form_submission!(%{form_id: form.id, data: %{}}, authorize?: false)

  defp rows, do: Ash.read!(FormFile, authorize?: false)

  describe "accept/2" do
    test "takes an Office file as it is, and says what its bytes are", ctx do
      bytes = office(".docx")
      assert {:ok, accepted} = accept(ctx, bytes, "C:\\docs\\My CV.pdf")

      assert File.read!(accepted.path) == bytes
      assert accepted.filename == "My CV.pdf.docx"
      assert accepted.byte_size == byte_size(bytes)
      assert accepted.sha256 == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
      assert accepted.content_type =~ "wordprocessingml"
    end

    test "scans the very bytes that will be stored, last", ctx do
      test = self()

      scanner(fn path ->
        send(test, {:scanned, File.read!(path)})
        :clean
      end)

      photo = photo(ctx)

      assert {:ok, accepted} = accept(ctx, photo, "me.JPG")
      stored = File.read!(accepted.path)

      assert_received {:scanned, ^photo}
      assert_received {:scanned, ^stored}
      refute_received {:scanned, _another}
      assert accepted.sha256 == Base.encode16(:crypto.hash(:sha256, stored), case: :lower)
    end

    test "removes a photo's metadata and keeps it the right way up", ctx do
      photo = photo(ctx)
      assert photo =~ "Jane Secret"
      assert {:ok, accepted} = accept(ctx, photo, "me.jpg")

      refute File.read!(accepted.path) =~ "Jane Secret"
      {:ok, image} = Image.open(accepted.path)
      assert {Image.width(image), Image.height(image)} == {20, 40}
    end

    @tag :qpdf
    test "removes a PDF's metadata", ctx do
      assert {:ok, accepted} = accept(ctx, PdfFixtures.pdf(metadata: true))
      assert accepted.content_type == "application/pdf"
      stored = File.read!(accepted.path)
      for marker <- ["Jane Author", "SecretApp"], do: refute(stored =~ marker)
    end

    @tag :qpdf
    test "refuses an encrypted PDF, with a password to open it or without", ctx do
      plain = file!(ctx, PdfFixtures.pdf())

      for {user, reason} <- [{"open-me", :encrypted}, {"", :restricted}] do
        out = plain <> "-#{reason}"

        {_output, 0} =
          System.cmd("qpdf", ["--encrypt", user, "owner", "256", "--", plain, out])

        assert Files.accept(out, "cv.pdf") == {:error, reason}
      end
    end

    @tag :qpdf
    test "refuses a damaged PDF", ctx do
      assert accept(ctx, "%PDF-1.7\nnot really") == {:error, :unreadable}
    end

    test "refuses macros, whatever the file is called", ctx do
      bytes = office(".docx", [{"word/vbaProject.bin", "x"}])
      assert accept(ctx, bytes, "cv.docx") == {:error, :macros}
    end

    test "goes by the bytes: an old Office file, a script and a web page are refused", ctx do
      for bytes <- [
            <<0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0::800>>,
            "#!/bin/sh\necho",
            "<html><script>1</script></html>",
            "<svg xmlns='http://www.w3.org/2000/svg'/>"
          ],
          do: assert(accept(ctx, bytes) == {:error, :unsupported_type})
    end

    test "takes 5 MB and not a byte more, nor nothing", ctx do
      assert accept(ctx, "") == {:error, :empty}
      max = Files.max_bytes()
      assert max == 5_000_000
      # At the limit the size passes, and only the type is wrong.
      assert accept(ctx, :binary.copy("x", max)) == {:error, :unsupported_type}
      assert accept(ctx, :binary.copy("x", max + 1)) == {:error, :too_large}
    end

    test "fails closed: infected, or no answer from the scanner", ctx do
      scanner({:infected, "Eicar"})
      assert accept(ctx, office(".docx")) == {:error, :infected}
      assert accept(ctx, photo(ctx)) == {:error, :infected}

      scanner({:error, :unreachable})
      assert accept(ctx, office(".docx")) == {:error, {:not_scanned, :unreachable}}

      Application.delete_env(:kiln_cms, KilnCMS.AntiVirus)
      assert {:error, {:not_scanned, _off}} = accept(ctx, office(".docx"))
    end

    test "nothing but the scanner reads an infected image first", ctx do
      scanner({:infected, "Eicar"})
      # Not an image at all, which only decoding it would show.
      assert accept(ctx, <<0xFF, 0xD8, 0xFF, "junk">>) == {:error, :infected}
      scanner(:clean)
      assert accept(ctx, <<0xFF, 0xD8, 0xFF, "junk">>) == {:error, :unreadable}
    end
  end

  describe "clean_filename/2" do
    test "keeps an ordinary name" do
      assert Files.clean_filename("Résumé (final).PDF", ".pdf") == "Résumé (final).PDF"
      assert Files.clean_filename("me.jpeg", ".jpg") == "me.jpeg"
    end

    test "drops paths, control and invisible characters, and leading dots" do
      assert Files.clean_filename("../../etc/passwd", ".pdf") == "passwd.pdf"
      assert Files.clean_filename("a\r\nb\0\u202Efdp.exe", ".pdf") == "abfdp.exe.pdf"
      assert Files.clean_filename(".htaccess", ".pdf") == "htaccess.pdf"
      assert Files.clean_filename(<<"a", 0xFF, ".pdf">>, ".pdf") == "a.pdf"
    end

    test "is never empty and never too long" do
      for name <- ["", "   ", "/", "...", ".pdf", "\u200B"],
          do: assert(Files.clean_filename(name, ".pdf") =~ ~r/\A[a-z]+\.pdf\z/)

      long = Files.clean_filename(String.duplicate("é", 400) <> ".pdf", ".pdf")
      assert String.length(long) == 255
      assert String.ends_with?(long, "é.pdf")
    end
  end

  describe "store/3" do
    setup ctx do
      {:ok, accepted} = accept(ctx, office(".docx"), "cv.docx")
      %{accepted: accepted, form: form!()}
    end

    test "stores the scanned bytes privately, under a row of the form's site", ctx do
      assert {:ok, file} = Files.store(ctx.accepted, ctx.form, "cv")

      assert file.storage_key =~ ~r/\Aform-[0-9a-f-]+\.docx\z/
      assert File.read!(Path.join(ctx.private, file.storage_key)) == File.read!(ctx.accepted.path)
      refute File.exists?(Path.join(Local.root(), file.storage_key))
      assert %DateTime{} = file.stored_at

      assert %{field_name: "cv", filename: "cv.docx", attached_at: nil, storage_profile_id: nil} =
               file

      assert file.form_id == ctx.form.id
      assert file.org_id == ctx.form.org_id
      assert file.sha256 == ctx.accepted.sha256
    end

    test "refuses a file that changed since it was scanned", ctx do
      File.write!(ctx.accepted.path, "something else")
      assert Files.store(ctx.accepted, ctx.form, "cv") == {:error, :changed}
      assert rows() == []
    end

    test "refuses inside a transaction", ctx do
      assert {:ok, {:error, :in_transaction}} =
               Repo.transaction(fn -> Files.store(ctx.accepted, ctx.form, "cv") end)

      assert rows() == []
    end

    test "a store that fails leaves a row for the sweep, which can't be attached", ctx do
      HookedStorage.install(%{store_private: {:error, :econnrefused}})
      assert Files.store(ctx.accepted, ctx.form, "cv") == {:error, :econnrefused}
      assert [%{stored_at: nil} = row] = rows()
      assert {:error, _stale} = Files.attach([row], entry!(ctx.form))
    end
  end

  describe "attach/2" do
    setup ctx do
      form = form!()

      files =
        for field <- ~w(cv letter) do
          {:ok, accepted} = accept(ctx, office(".docx"), "#{field}.docx")
          {:ok, file} = Files.store(accepted, form, field)
          file
        end

      %{form: form, files: files}
    end

    test "links every file to the entry", %{form: form, files: files} do
      entry = entry!(form)
      assert {:ok, attached} = Files.attach(files, entry)
      assert Enum.all?(attached, &(&1.form_submission_id == entry.id and &1.attached_at))
    end

    test "links none when one can't be: used already, or another form's", ctx do
      [first, second] = ctx.files
      assert {:ok, [_]} = Files.attach([first], entry!(ctx.form))

      assert {:error, _stale} = Files.attach([second, first], entry!(ctx.form))
      assert {:error, _stale} = Files.attach([second], entry!(form!()))
      assert Ash.reload!(second, authorize?: false).form_submission_id == nil
    end

    test "not one of another site", ctx do
      org = KilnCMS.OrgFixtures.org("ff")

      form =
        CMS.create_form!(%{name: "F", slug: "ff-other"}, authorize?: false, tenant: org.id)

      entry =
        CMS.create_form_submission!(%{form_id: form.id, data: %{}},
          authorize?: false,
          tenant: org.id
        )

      assert {:error, _stale} = Files.attach(ctx.files, entry)
    end
  end
end
