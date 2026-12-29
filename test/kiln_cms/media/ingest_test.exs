defmodule KilnCMS.Media.IngestTest do
  @moduledoc """
  The shared media ingest pipeline (#487).

  The upload path is covered end-to-end by `KilnCMSWeb.MediaLiveTest`, which
  now runs through this module. What is pinned here is the part that has no
  other caller and the most to lose: `store_url/2` is pointed at URLs taken
  from a file someone uploaded, which makes it a server-side request forgery
  primitive if it fetches whatever it is handed.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Media.Ingest

  defp actor do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "ingest-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  describe "job_tenant/2 (#1658)" do
    import ExUnit.CaptureLog

    test "a job's own org_id is its tenant, silently" do
      org_id = Ash.UUID.generate()

      assert capture_log(fn ->
               assert Ingest.job_tenant(%{"org_id" => org_id}, __MODULE__) == {:ok, org_id}
             end) == ""
    end

    test "a job without one is cancelled — never defaulted — with an error naming the worker" do
      for args <- [%{"media_item_id" => "m1"}, %{"media_item_id" => "m1", "org_id" => nil}] do
        log =
          capture_log(fn ->
            assert {:cancel, "job has no org_id"} =
                     Ingest.job_tenant(args, KilnCMS.Media.AVWorker)
          end)

        assert log =~ "[error]"
        assert log =~ "KilnCMS.Media.AVWorker"
        assert log =~ ~s("m1")
      end
    end
  end

  describe "store_url/2 refuses unsafe targets" do
    test "loopback" do
      assert {:error, {:unsafe_url, _}} = Ingest.store_url("http://localhost/pic.jpg")
      assert {:error, {:unsafe_url, _}} = Ingest.store_url("http://127.0.0.1/pic.jpg")
    end

    test "private ranges" do
      assert {:error, {:unsafe_url, _}} = Ingest.store_url("http://10.0.0.5/pic.jpg")
      assert {:error, {:unsafe_url, _}} = Ingest.store_url("http://192.168.1.1/pic.jpg")
    end

    # The single most valuable target on a cloud host.
    test "the cloud metadata endpoint" do
      assert {:error, {:unsafe_url, _}} =
               Ingest.store_url("http://169.254.169.254/latest/meta-data/")
    end

    test "a non-http scheme" do
      assert {:error, {:unsafe_url, _}} = Ingest.store_url("file:///etc/passwd")
      assert {:error, {:unsafe_url, _}} = Ingest.store_url("gopher://example.com/")
    end

    test "garbage that is not a URL at all" do
      assert {:error, {:unsafe_url, _}} = Ingest.store_url("not a url")
      assert {:error, {:unsafe_url, _}} = Ingest.store_url("")
    end
  end

  describe "store_url/2 fetching (#487)" do
    # Everything past the SSRF refusals above used to be untestable: `download/1`
    # took no `req_options`, so the only way to reach it was the real network.
    # These go through `Req.Test` via `Ingest.req_options/0` instead. The byte
    # cap and redirect mechanics themselves are `SafeFetchTest`'s job; what is
    # pinned here is what Ingest does with each answer.

    # 1x1 PNG — the same bytes `AVQuarantineTest` uses.
    defp png do
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
      )
    end

    # Serves `png/0` and reports each request to the test, so a test can assert
    # how many requests were made as well as what came back.
    defp serve(status \\ 200, headers \\ []) do
      test = self()

      Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
        send(test, {:fetched, conn.request_path})

        conn =
          Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_resp_header(c, k, v) end)

        Plug.Conn.send_resp(conn, status, if(status in 200..299, do: png(), else: ""))
      end)
    end

    defp media_count, do: KilnCMS.CMS.MediaItem |> Ash.read!(authorize?: false) |> length()

    test "stores what was served as an image, named after the URL's last segment" do
      serve()

      assert {:ok, item} =
               Ingest.store_url("https://media.test/wp-content/uploads/cat.png", actor: actor())

      assert item.filename == "cat.png"
      assert item.content_type == "image/png"
      assert_received {:fetched, "/wp-content/uploads/cat.png"}

      # A stored PNG, not the served bytes verbatim: every image is re-encoded by
      # `ImageProcessor.strip_metadata/2` on the way in (#215 — uploaded photos
      # carry GPS and device data), so the blob gains chunks the source did not
      # have. What must hold is that a real image landed under the item's key.
      assert {:ok, <<137, 80, 78, 71, 13, 10, 26, 10, _rest::binary>>} =
               KilnCMS.Storage.fetch(item.storage_key)
    end

    test "a percent-encoded filename is decoded, since editors search by it" do
      serve()

      assert {:ok, item} =
               Ingest.store_url("https://media.test/uploads/my%20cat.png", actor: actor())

      assert item.filename == "my cat.png"
    end

    test "a URL with no last segment gets a generated name, never an empty one" do
      # WordPress attachment URLs end in a filename, but an export can carry a
      # bare host or a trailing slash. An empty filename is not something an
      # editor can find the item by, so the fallback is a generated name.
      serve()

      assert {:ok, item} = Ingest.store_url("https://media.test/", actor: actor())
      assert "imported-" <> _ = item.filename
    end

    test "a non-2xx answer is an error naming the status, and stores nothing" do
      serve(404)
      before = media_count()

      assert {:error, {:http_status, 404}} =
               Ingest.store_url("https://media.test/gone.png", actor: actor())

      assert media_count() == before
    end

    test "a redirect is reported, not followed — even one pointing somewhere private" do
      # Ingest takes SafeFetch's default of no redirects. A followed redirect is
      # a fresh resolution the address pin never sees, so an exported file that
      # points at a host answering `302 Location: http://169.254.169.254/` must
      # produce one request and an error, never a second request.
      serve(302, [{"location", "http://169.254.169.254/latest/meta-data/"}])

      assert {:error, {:http_status, 302}} =
               Ingest.store_url("https://media.test/moved.png", actor: actor())

      assert_received {:fetched, "/moved.png"}
      refute_received {:fetched, _}
    end

    test "a transport failure is an error, not a crash, and stores nothing" do
      # The importer treats every `{:error, _}` as "skip this asset and carry on";
      # an exception here would cost the whole run instead.
      Req.Test.stub(KilnCMS.Media.Ingest, &Req.Test.transport_error(&1, :econnrefused))
      before = media_count()

      assert {:error, _reason} = Ingest.store_url("https://media.test/cat.png", actor: actor())
      assert media_count() == before
    end
  end

  describe "store_url/2 :fetch_timeout (#2720)" do
    # The importer fetches hundreds of URLs one after another per host, and
    # SafeFetch's `receive_timeout` is a gap between chunks rather than a total.
    # `:fetch_timeout` is the wall-clock bound that makes one stalled server cost
    # one asset.

    # Serves `png/0` after `delay` ms.
    defp serve_after(delay) do
      Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
        Process.sleep(delay)
        Plug.Conn.send_resp(conn, 200, png())
      end)
    end

    test "a download past the deadline is an error naming it, and stores nothing" do
      serve_after(500)
      before = media_count()

      assert {:error, {:fetch_timeout, 50}} =
               Ingest.store_url("https://media.test/slow.png", actor: actor(), fetch_timeout: 50)

      assert media_count() == before
    end

    test "a download inside the deadline is stored as usual" do
      serve_after(50)

      assert {:ok, item} =
               Ingest.store_url("https://media.test/cat.png",
                 actor: actor(),
                 fetch_timeout: 5_000
               )

      assert item.filename == "cat.png"
    end

    test "without the option a slow download is not cut short" do
      # The bound is opt-in: a caller that passes none (the upload API's
      # import-url passes one, `Upload.import_fetch_timeout/0`) waits as long
      # as SafeFetch's per-chunk timeout lets the download run.
      serve_after(200)

      assert {:ok, _item} = Ingest.store_url("https://media.test/cat.png", actor: actor())
    end

    test "a download that raises is this asset's error, not the caller's crash" do
      Req.Test.stub(KilnCMS.Media.Ingest, fn _conn -> raise "boom" end)
      before = media_count()

      assert {:error, {:fetch_crashed, message}} =
               Ingest.store_url("https://media.test/cat.png",
                 actor: actor(),
                 fetch_timeout: 5_000
               )

      # What it raised, not its message, which could quote the URL.
      assert message == "RuntimeError"
      assert media_count() == before
    end

    test "a bound that is not a positive integer is refused, not read as no bound" do
      # The stub would answer at once, so an unbounded fetch would succeed.
      serve_after(0)
      before = media_count()

      for bad <- [0, -1, :infinity, 1.5] do
        assert_raise ArgumentError, ~r/:fetch_timeout must be a positive integer/, fn ->
          Ingest.store_url("https://media.test/cat.png", actor: actor(), fetch_timeout: bad)
        end
      end

      assert media_count() == before
    end
  end

  describe "store_file/3" do
    test "refuses a file no processor recognises, and writes nothing" do
      path = Path.join(System.tmp_dir!(), "ingest-#{System.unique_integer([:positive])}.bin")
      File.write!(path, "this is not an image, a video, or a document")

      on_exit(fn -> File.rm(path) end)

      assert {:error, _reason} = Ingest.store_file(path, "junk.bin", actor: actor())
    end

    test "leaves the caller's file in place" do
      path = Path.join(System.tmp_dir!(), "ingest-#{System.unique_integer([:positive])}.bin")
      File.write!(path, "junk")
      on_exit(fn -> File.rm(path) end)

      Ingest.store_file(path, "junk.bin", actor: actor())

      assert File.exists?(path)
    end

    # #807 stripped PDF metadata in `MediaLive`'s own upload chain. Moving that
    # chain into this module (#487) could silently drop it — nothing else asserts
    # that an INGESTED pdf is stripped, only that `DocumentProcessor` can strip
    # one. So the guarantee is pinned against the blob that actually gets stored.
    @tag :qpdf
    test "a pdf is stored stripped of its metadata" do
      path = Path.join(System.tmp_dir!(), "ingest-#{System.unique_integer([:positive])}.pdf")
      File.write!(path, KilnCMS.PdfFixtures.pdf(metadata: true))
      on_exit(fn -> File.rm(path) end)

      assert {:ok, item} = Ingest.store_file(path, "report.pdf", actor: actor())

      {:ok, stored} = KilnCMS.Storage.fetch(item.storage_key)

      # The STORED blob, not the strip's return value: the bug this guards
      # against is storing the original after stripping a copy.
      for marker <- KilnCMS.PdfFixtures.metadata_markers() do
        refute String.contains?(stored, marker), "#{marker} survived into the stored blob"
      end

      # That the content survives a strip is `DocumentProcessorTest`'s job (it
      # expands the compressed streams to check). Here it is enough that what
      # landed is still a PDF and not a truncated or empty file.
      assert String.starts_with?(stored, "%PDF-")
      assert byte_size(stored) > 100
    end

    # #808: `DocumentProcessor.strip_metadata/1` only knows PDF (it shells out
    # to qpdf, which cannot open a zip at all). Before this only PDF ever
    # reached the `:document` kind, so nothing pinned that a non-PDF document
    # is stored rather than refused with `:strip_failed` from a qpdf call
    # that was never going to succeed.
    test "a docx is stored as uploaded, with no strip attempt" do
      path = Path.join(System.tmp_dir!(), "ingest-#{System.unique_integer([:positive])}.docx")

      {:ok, {_name, bin}} =
        :zip.create(
          ~c"in_memory.docx",
          [
            {~c"[Content_Types].xml", "<Types/>"},
            {~c"word/document.xml", "<document>hello</document>"}
          ],
          [:memory]
        )

      File.write!(path, bin)
      on_exit(fn -> File.rm(path) end)

      assert {:ok, item} = Ingest.store_file(path, "report.docx", actor: actor())

      assert item.content_type ==
               "application/vnd.openxmlformats-officedocument.wordprocessingml.document"

      {:ok, stored} = KilnCMS.Storage.fetch(item.storage_key)
      assert stored == bin
    end
  end

  describe "max_upload_size/0" do
    test "is the ceiling the upload UI advertises" do
      assert Ingest.max_upload_size() == 500_000_000
    end
  end

  # #820: an MP4 off a phone carries GPS, device model, OS version and often a
  # local wall-clock creation date. ffmpeg is an OPTIONAL dependency, so the
  # guarantee is conditional — and these two tests pin exactly what the
  # condition is, which is the part an operator has to be able to rely on.
  #
  # The no-ffmpeg branch is where the privacy promise is weakest, so it is
  # pinned here; the strip-succeeds branch is pinned in `AVProcessorTest`
  # behind the `:ffmpeg` tag, where ffprobe can read the output back and show
  # the GPS is actually gone.
  #
  # Both of the no-ffmpeg tests below are `:no_ffmpeg`-tagged rather than
  # wrapped in `if available?() do :ok else ... end`. The wrapped form was the
  # first cut and it was wrong: on any machine with ffmpeg it reported green
  # having asserted nothing, which is precisely what `test/test_helper.exs`
  # warns about two comments running.
  describe "A/V metadata stripping (#820)" do
    # Minimal ISO-BMFF: a 4-byte size, `ftyp`, then an allowlisted brand.
    defp mp4_path do
      path = Path.join(System.tmp_dir!(), "ingest-#{System.unique_integer([:positive])}.mp4")
      File.write!(path, <<0, 0, 0, 24>> <> "ftyp" <> "isom" <> String.duplicate("\0", 64))
      on_exit(fn -> File.rm(path) end)
      path
    end

    @tag :no_ffmpeg
    test "without ffmpeg the upload still lands, and says so" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, item} = Ingest.store_file(mp4_path(), "clip.mp4", actor: actor())
          assert item.content_type == "video/mp4"
        end)

      # The gap must be visible rather than assumed away.
      assert log =~ "container metadata intact"
      assert log =~ "Install ffmpeg"
    end

    @tag :no_ffmpeg
    test "require_av_metadata_strip refuses, and blames the server not the file" do
      previous = Application.fetch_env(:kiln_cms, :require_av_metadata_strip)
      Application.put_env(:kiln_cms, :require_av_metadata_strip, true)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:kiln_cms, :require_av_metadata_strip, value)
          :error -> Application.delete_env(:kiln_cms, :require_av_metadata_strip)
        end
      end)

      # `:av_strip_unavailable`, not `:strip_failed` — the two get different
      # words in front of an editor, because retrying fixes exactly one of
      # them and the PDF-flavoured `:unavailable` copy names the wrong
      # subsystem entirely.
      assert {:error, :av_strip_unavailable} =
               Ingest.store_file(mp4_path(), "clip.mp4", actor: actor())
    end

    # #1100. Every other strip failure is a standing property of the host or the
    # file — ffmpeg is absent, or this container will never remux — and the
    # default stores the upload rather than making it permanently unuploadable.
    # Running out of temp disk is none of those: it is transient, retrying
    # works, and it is the one condition under which the privacy guarantee
    # lapses while nobody is watching. So it is refused whatever the flag says,
    # and this test asserts that with the flag explicitly OFF.
    @tag :ffmpeg
    test "no temp space refuses the upload even with the strip not required" do
      previous = Application.fetch_env(:kiln_cms, :require_av_metadata_strip)
      Application.put_env(:kiln_cms, :require_av_metadata_strip, false)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:kiln_cms, :require_av_metadata_strip, value)
          :error -> Application.delete_env(:kiln_cms, :require_av_metadata_strip)
        end
      end)

      # A file whose `stat` size no disk can hold a copy of, written as a hole
      # rather than 8 TB of bytes. `max_bytes` is raised past it so the size cap
      # — which is checked first, and would otherwise refuse this as
      # `:too_large` — is not what the assertion ends up measuring.
      size = 8_000_000_000_000
      path = Path.join(System.tmp_dir!(), "ingest-#{System.unique_integer([:positive])}.mp4")

      {:ok, fd} = :file.open(path, [:write, :binary])
      :ok = :file.write(fd, <<0, 0, 0, 24>> <> "ftyp" <> "isom" <> String.duplicate("\0", 64))
      :ok = :file.pwrite(fd, size, <<0>>)
      :ok = :file.close(fd)
      on_exit(fn -> File.rm(path) end)

      assert File.stat!(path).size == size + 1

      assert {:error, :av_strip_no_space} =
               Ingest.store_file(path, "huge.mp4", actor: actor(), max_bytes: size + 2)
    end

    # A caption track is text this codebase already parsed — there is no
    # container metadata, and it must not be routed through ffmpeg.
    test "a WebVTT track is stored without a strip attempt" do
      path = Path.join(System.tmp_dir!(), "ingest-#{System.unique_integer([:positive])}.vtt")
      File.write!(path, "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHello\n")
      on_exit(fn -> File.rm(path) end)

      assert {:ok, item} = Ingest.store_file(path, "captions.vtt", actor: actor())
      assert item.content_type == "text/vtt"
    end
  end
end
