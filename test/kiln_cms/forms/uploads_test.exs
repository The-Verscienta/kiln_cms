defmodule KilnCMS.Forms.UploadsTest do
  @moduledoc """
  A form's file field through `KilnCMS.Forms.submit/3` (#2263): what is refused
  before a file is read, what the scanner and the store decide, and what is
  left behind when an entry is refused.
  """
  # async: false: the scanner, the store and the rate limiter are VM-global.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.FormUploadCase

  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Availability
  alias KilnCMS.Forms.Uploads

  @moduletag :capture_log
  @moduletag :tmp_dir

  setup :uploads_on

  defmodule NoPrivateStore do
    @moduledoc false
    def private_available?, do: false
  end

  defp key, do: "test-#{System.unique_integer([:positive])}"

  defp submit(form, params, opts \\ []),
    do: Forms.submit(form, checked(params), [client_key: key()] ++ opts)

  defp stored(%{private: private}), do: private |> File.ls!() |> Enum.reject(&(&1 =~ "marker"))

  describe "a file that is accepted" do
    test "is scanned, stored privately and attached; the entry holds its name only", ctx do
      form = form_with([file_field(), %{name: "note", field_type: :string}])
      recording_scanner()

      assert {:ok, entry} =
               submit(form, %{"cv" => upload(ctx, docx(), "C:\\me\\My CV.docx"), "note" => "hi"})

      assert entry.data == %{"cv" => "My CV.docx", "note" => "hi"}
      assert_received {:scanned, _path}

      assert [file] = file_rows()
      assert file.form_submission_id == entry.id
      assert file.field_name == "cv"
      assert file.filename == "My CV.docx"
      assert file.attached_at
      assert [_one] = stored(ctx)
      refute inspect(entry.data) =~ file.storage_key
    end

    test "an optional file field may be left empty", ctx do
      form =
        form_with([file_field("cv", %{required: false}), %{name: "note", field_type: :string}])

      recording_scanner()

      for nothing <- [%{}, %{"cv" => ""}, %{"cv" => []}] do
        assert {:ok, entry} = submit(form, Map.put(nothing, "note", "hi"))
        assert entry.data == %{"note" => "hi"}
      end

      refute_received {:scanned, _path}
      assert file_rows() == []
      assert stored(ctx) == []
    end

    test "a file of exactly the per-file limit is taken; one byte more is not", ctx do
      form = form_with([file_field()])
      at_limit = docx(Uploads.max_bytes())

      assert {:ok, _entry} = submit(form, %{"cv" => upload(ctx, at_limit)})

      recording_scanner()
      over = at_limit <> <<0>>
      assert {:error, %{"cv" => "is too large"}} = submit(form, %{"cv" => upload(ctx, over)})
      refute_received {:scanned, _path}
    end

    test "two fields within the total are both stored", ctx do
      form = form_with([file_field("cv"), file_field("letter")])

      assert {:ok, entry} =
               submit(form, %{
                 "cv" => upload(ctx, docx(), "cv.docx"),
                 "letter" => upload(ctx, docx(), "letter.docx")
               })

      assert entry.data == %{"cv" => "cv.docx", "letter" => "letter.docx"}
      assert length(file_rows()) == 2
    end
  end

  describe "refused before any file is read" do
    setup do
      recording_scanner()
      :ok
    end

    test "a required file field left empty", _ctx do
      form = form_with([file_field()])
      assert {:error, %{"cv" => "is required"}} = submit(form, %{})
      assert {:error, %{"cv" => "is required"}} = submit(form, %{"cv" => "  "})
      refute_received {:scanned, _path}
    end

    test "the files of two fields over the total together", ctx do
      form = form_with([file_field("cv"), file_field("letter")])
      half = docx(div(Uploads.max_total_bytes(), 2))

      assert {:ok, _entry} =
               submit(form, %{"cv" => upload(ctx, half), "letter" => upload(ctx, half)})

      params = %{"cv" => upload(ctx, half), "letter" => upload(ctx, half <> <<0>>)}
      assert {:error, errors} = submit(form, params)
      assert errors == %{Forms.files_field() => "are too large together"}
      assert length(file_rows()) == 2
    end

    test "an empty file, and bytes that are no accepted type whatever the name says", ctx do
      form = form_with([file_field()])

      assert {:error, %{"cv" => "is empty"}} = submit(form, %{"cv" => upload(ctx, "")})

      for bytes <- ["MZ" <> String.duplicate("x", 500), String.duplicate(<<0>>, 4_000_000)] do
        assert {:error, %{"cv" => "is not a type of file this form takes"}} =
                 submit(form, %{"cv" => upload(ctx, bytes, "cv.pdf")})
      end

      refute_received {:scanned, _path}
      assert file_rows() == []
    end

    test "text, a map that looks like an upload, or several files for a file field", ctx do
      form = form_with([file_field()])

      for not_a_file <- [
            "cv.pdf",
            %{"path" => "/etc/passwd", "filename" => "x.pdf"},
            %{path: "/etc/passwd", filename: "x.pdf"},
            42
          ] do
        assert {:error, %{"cv" => "must be a file"}} = submit(form, %{"cv" => not_a_file})
      end

      two = [upload(ctx, docx()), upload(ctx, docx())]
      assert {:error, %{"cv" => "takes one file only"}} = submit(form, %{"cv" => two})

      refute_received {:scanned, _path}
      assert file_rows() == []
    end

    test "a file for a field that is not a file field is an error, never a crash", ctx do
      form =
        form_with([
          %{name: "note", field_type: :string},
          %{name: "picks", field_type: :checkboxes, options: ["a", "b"]}
        ])

      assert {:error, %{"note" => "is not valid"}} =
               submit(form, %{"note" => upload(ctx, docx())})

      assert {:error, %{"picks" => "is not valid"}} =
               submit(form, %{"picks" => [upload(ctx, docx())]})

      refute_received {:scanned, _path}
    end

    test "a file for a name the form doesn't have is never looked at", ctx do
      form = form_with([%{name: "note", field_type: :string}])
      assert {:ok, entry} = submit(form, %{"note" => "hi", "other" => upload(ctx, docx())})
      assert entry.data == %{"note" => "hi"}
      refute_received {:scanned, _path}
      assert file_rows() == []
    end

    test "a file for a field its condition hides is dropped unread", ctx do
      form =
        form_with([
          %{name: "apply", field_type: :boolean},
          file_field("cv", %{
            condition: %{
              action: :show,
              rule: %{"field" => "apply", "op" => "eq", "value" => true}
            }
          })
        ])

      assert {:ok, entry} = submit(form, %{"apply" => "false", "cv" => upload(ctx, docx())})
      assert entry.data == %{"apply" => false}
      assert Forms.discarded_fields(entry) == ["cv"]
      refute_received {:scanned, _path}
      assert file_rows() == []

      # Shown, it is required again.
      assert {:error, %{"cv" => "is required"}} = submit(form, %{"apply" => "true"})
    end

    test "a tripped honeypot", ctx do
      form = form_with([file_field()])
      assert {:ok, :discarded} = submit(form, %{"cv" => upload(ctx, docx()), "website" => "x"})
      refute_received {:scanned, _path}
      assert file_rows() == []
    end

    test "another field's error", ctx do
      form = form_with([file_field(), %{name: "email", field_type: :email, required: true}])

      assert {:error, %{"email" => "must be an email address"}} =
               submit(form, %{"cv" => upload(ctx, docx()), "email" => "nope"})

      refute_received {:scanned, _path}
    end
  end

  describe "a later field's condition on a file field" do
    test "sees whether a file was chosen, and nothing else", ctx do
      form =
        form_with([
          file_field("cv", %{required: false}),
          %{
            name: "why",
            field_type: :string,
            required: true,
            condition: %{action: :show, rule: %{"field" => "cv", "op" => "empty"}}
          }
        ])

      assert {:error, %{"why" => "is required"}} = submit(form, %{})
      assert {:ok, entry} = submit(form, %{"cv" => upload(ctx, docx())})
      assert Map.keys(entry.data) == ["cv"]
    end

    test "only empty and not_empty fit a file field" do
      for op <- ~w(empty not_empty), do: assert(Forms.Logic.op_allowed?(op, :file))
      for op <- ~w(eq neq contains gt lt in), do: refute(Forms.Logic.op_allowed?(op, :file))
    end
  end

  describe "what the scanner and the tools decide" do
    test "a file the scanner refuses reads like a damaged one, and stores nothing", ctx do
      form = form_with([file_field()])
      scanner({:infected, "Eicar-Signature"})

      assert {:error, %{"cv" => message}} = submit(form, %{"cv" => upload(ctx, docx())})
      assert message == Uploads.refusal_message(:unreadable)
      refute message =~ "Eicar"
      assert file_rows() == []
      assert stored(ctx) == []
    end

    test "a scanner that is set up but down says try again later, and the form stays open",
         ctx do
      form = form_with([file_field()])

      for down <- [{:error, :unreachable}, {:error, :timeout}, {:error, :busy}] do
        scanner(down)
        assert Availability.uploads_status(form) == :open

        assert {:error, %{"cv" => "could not be checked right now, try again later"}} =
                 submit(form, %{"cv" => upload(ctx, docx())})
      end

      assert file_rows() == []
    end

    test "a file with macros, and a second file's refusal leaves no first one behind", ctx do
      form = form_with([file_field("cv"), file_field("letter")])
      macros = KilnCMS.OfficeFixtures.office(".docx", [{"word/vbaProject.bin", "x"}])

      assert {:error, errors} =
               submit(form, %{"cv" => upload(ctx, docx()), "letter" => upload(ctx, macros)})

      assert errors == %{"letter" => "has macros, which are not accepted"}
      assert file_rows() == []
      assert stored(ctx) == []
    end
  end

  describe "uploads off" do
    test "each missing piece turns them off, and says which", _ctx do
      form = form_with([file_field()])
      assert Uploads.available?(form.org_id)

      pdf_tool(false)
      assert Uploads.off_reason(form.org_id) == :no_pdf_tool
      pdf_tool(true)

      storage = Application.get_env(:kiln_cms, KilnCMS.Storage, [])
      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Storage, storage) end)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Storage,
        Keyword.put(storage, :adapter, __MODULE__.NoPrivateStore)
      )

      assert Uploads.off_reason(form.org_id) == :no_private_storage
      Application.put_env(:kiln_cms, KilnCMS.Storage, storage)

      no_scanner()
      assert Uploads.off_reason(form.org_id) == :no_scanner
      refute Uploads.available?(form.org_id)
    end

    test "a required file field closes the form, for a bot and a person alike", ctx do
      form = form_with([file_field()])
      no_scanner()

      assert Availability.uploads_status(form) == {:closed, :uploads_off}
      assert Availability.render_status(form) == {:closed, :uploads_off}

      for params <- [%{"cv" => upload(ctx, docx())}, %{"website" => "bot"}, %{}] do
        assert {:error, {:closed, :uploads_off}} = submit(form, params)
      end

      assert Availability.reason_text(:uploads_off) == "uploads_off"
      # Never the admin's own closed message: they did not close it.
      assert Availability.closed_text(%{closed_message: "See you in May"}, :uploads_off) =~
               "files"

      assert file_rows() == []
    end

    test "a required file field its condition hides still closes the form", _ctx do
      form =
        form_with([
          %{name: "apply", field_type: :boolean},
          file_field("cv", %{
            condition: %{
              action: :show,
              rule: %{"field" => "apply", "op" => "eq", "value" => true}
            }
          })
        ])

      no_scanner()
      assert {:error, {:closed, :uploads_off}} = submit(form, %{"apply" => "false"})
    end

    test "an optional file field: the form works, and a file sent anyway is refused", ctx do
      form =
        form_with([file_field("cv", %{required: false}), %{name: "note", field_type: :string}])

      no_scanner()

      assert Availability.uploads_status(form) == :open
      assert {:ok, entry} = submit(form, %{"note" => "hi"})
      assert entry.data == %{"note" => "hi"}

      assert {:error, %{"cv" => "can't take a file right now, send the form without it"}} =
               submit(form, %{"note" => "hi", "cv" => upload(ctx, docx())})

      assert file_rows() == []
    end
  end

  describe "a route that takes no file (uploads: false)" do
    test "refuses a form with a required file field, before the honeypot", ctx do
      form = form_with([file_field()])
      recording_scanner()

      for params <- [%{}, %{"cv" => upload(ctx, docx())}, %{"website" => "bot"}] do
        assert {:error, {:unsupported, :file_upload}} = submit(form, params, uploads: false)
      end

      refute_received {:scanned, _path}
    end

    test "takes a form with an optional one, and refuses a file sent for it", ctx do
      form =
        form_with([file_field("cv", %{required: false}), %{name: "note", field_type: :string}])

      recording_scanner()

      assert {:ok, _entry} = submit(form, %{"note" => "hi"}, uploads: false)

      assert {:error, %{"cv" => "can't be sent through the API"}} =
               submit(form, %{"cv" => upload(ctx, docx())}, uploads: false)

      refute_received {:scanned, _path}
    end
  end

  describe "the byte budget" do
    # One file fits an address's budget, two don't; thirteen fit the form's.
    @per_address 1_000
    @per_form 10_000

    setup do
      limits = %{
        form_upload_bytes: {@per_address, :timer.minutes(1)},
        form_upload_form_bytes: {@per_form, :timer.minutes(10)}
      }

      Application.put_env(:kiln_cms, KilnCMSWeb.RateLimit, limits: limits)
      :ok
    end

    test "an address over its bytes is refused before the scan; another address is not",
         ctx do
      form = form_with([file_field()])
      file = docx()
      assert byte_size(file) in div(@per_address, 2)..@per_address
      one = key()

      assert {:ok, _entry} =
               Forms.submit(form, checked(%{"cv" => upload(ctx, file)}), client_key: one)

      recording_scanner()

      assert {:error, errors} =
               Forms.submit(form, checked(%{"cv" => upload(ctx, file)}), client_key: one)

      assert errors == %{
               Forms.files_field() => "too many files were sent recently, try again later"
             }

      refute_received {:scanned, _path}

      assert {:ok, _entry} =
               Forms.submit(form, checked(%{"cv" => upload(ctx, file)}), client_key: key())
    end

    test "a file sent to a form with no human check is never charged or scanned", ctx do
      file = docx()
      one = key()
      recording_scanner()

      # A form that asks for no check, then forms that ask for one the
      # operator has since turned off for forms.
      for attrs <- [%{challenge: :off}, %{}] do
        if attrs == %{}, do: KilnCMS.ChallengeFixtures.enable!()

        unchecked =
          form_with(
            [file_field("cv", %{required: false}), %{name: "note", field_type: :string}],
            attrs
          )

        needs_file = form_with([file_field()], attrs)
        if attrs == %{}, do: KilnCMS.ChallengeFixtures.enable!(forms: false)

        refute Uploads.available_for?(unchecked)
        assert Uploads.form_off_reason(unchecked) == :no_human_check

        for _n <- 1..3 do
          assert {:error, %{"cv" => _refused}} =
                   Forms.submit(unchecked, checked(%{"cv" => upload(ctx, file)}), client_key: one)
        end

        assert Availability.uploads_status(needs_file) == {:closed, :uploads_off}

        assert {:error, {:closed, :uploads_off}} =
                 Forms.submit(needs_file, checked(%{"cv" => upload(ctx, file)}), client_key: one)
      end

      refute_received {:scanned, _path}
      assert file_rows() == []

      # Nothing was charged to the address: its one file still fits.
      KilnCMS.ChallengeFixtures.enable!(forms: true)
      form = form_with([file_field()])
      assert Uploads.available_for?(form)

      assert {:ok, _entry} =
               Forms.submit(form, checked(%{"cv" => upload(ctx, file)}), client_key: one)
    end

    test "a form over its bytes refuses every address; bytes that are no file are not charged",
         ctx do
      form = form_with([file_field()])
      file = docx()

      for _junk <- 1..20 do
        assert {:error, %{"cv" => _not_a_type}} =
                 submit(form, %{"cv" => upload(ctx, String.duplicate("x", 2_000))})
      end

      taken =
        Enum.count(1..20, fn _n ->
          match?({:ok, _entry}, submit(form, %{"cv" => upload(ctx, file)}))
        end)

      assert taken == div(@per_form, byte_size(file))
    end

    test "a sender with no known address shares one budget", ctx do
      form = form_with([file_field()])
      file = docx()

      results =
        for _n <- 1..3,
            do: Forms.submit(form, checked(%{"cv" => upload(ctx, file)}), client_key: nil)

      assert Enum.count(results, &match?({:ok, _entry}, &1)) == div(@per_address, byte_size(file))
    end
  end

  describe "an entry refused after its file was stored" do
    test "a full form is refused before the scan when it is plainly full", ctx do
      form = form_with([file_field()], %{max_entries: 1})
      assert {:ok, _entry} = submit(form, %{"cv" => upload(ctx, docx())})

      recording_scanner()
      assert {:error, {:closed, :full}} = submit(form, %{"cv" => upload(ctx, docx())})
      refute_received {:scanned, _path}
      assert length(file_rows()) == 1
    end

    test "an address over the per-address limit: the file is given up at once", ctx do
      form =
        form_with(
          [file_field(), %{name: "email", field_type: :email, required: true}],
          %{max_entries_per_email: 1}
        )

      params = fn -> %{"cv" => upload(ctx, docx()), "email" => "a@example.com"} end
      assert {:ok, entry} = submit(form, params.())
      assert {:error, %{"email" => _used}} = submit(form, params.())

      assert [kept, released] = Enum.sort_by(file_rows(), &is_nil(&1.form_submission_id))
      assert kept.form_submission_id == entry.id
      assert is_nil(released.form_submission_id)
      # Due now, like the file of a deleted entry: not in an hour.
      assert released.attached_at

      assert [job] = all_enqueued(worker: KilnCMS.Forms.FileSweepWorker)
      assert job.args["released"] == true

      assert %{deleted: 1} = KilnCMS.Forms.FileSweepWorker.run(form.org_id)
      assert [_only_the_entrys] = file_rows()
      assert [_one] = stored(ctx)
    end

    test "a file the sweep has claimed can't be attached, and the entry is not stored", ctx do
      form = form_with([file_field()])
      {:ok, accepted} = KilnCMS.Forms.Files.accept(upload(ctx, docx()).path, "cv.docx")
      {:ok, file} = KilnCMS.Forms.Files.store(accepted, form, "cv")

      KilnCMS.Repo.query!("UPDATE form_files SET sweep_claimed_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(file.id)
      ])

      assert {:error, _stale} =
               CMS.create_form_submission(
                 %{form_id: form.id, data: %{"cv" => "cv.docx"}},
                 actor: Forms.system(),
                 tenant: form.org_id,
                 context: %{form_files: [file]}
               )

      assert CMS.recent_form_submissions!(form.id, authorize?: false) == []
    end
  end

  describe "what leaves with the entry" do
    test "the entry holds the file's name and nothing else, and the autoresponder not even that",
         ctx do
      form = form_with([file_field(), %{name: "email", field_type: :email, required: true}])

      assert {:ok, entry} =
               submit(form, %{"cv" => upload(ctx, docx(), "cv.docx"), "email" => "a@example.com"})

      [file] = file_rows()

      {subject, body} =
        KilnCMS.Forms.Autoresponder.render(
          %{form | autoresponder_subject: "Got [field:cv]", autoresponder_body: "[field:cv]"},
          form.fields,
          entry.data
        )

      assert entry.data["cv"] == "cv.docx"
      assert subject == "Got "
      assert body == ""

      for text <- [subject, body, inspect(entry.data)] do
        refute text =~ file.storage_key
        refute text =~ file.id
      end
    end
  end

  describe "the field's own rules" do
    test "a file field takes no options, placeholder, default or range, and is never retyped" do
      form = form_with([file_field(), %{name: "note", field_type: :string}])
      [cv, note] = Enum.sort_by(form.fields, & &1.name)

      for bad <- [
            %{options: ["a"]},
            %{placeholder: "x"},
            %{default_value: "x"},
            %{max_value: 3.0}
          ] do
        assert {:error, _error} = CMS.update_form_field(cv, bad, authorize?: false)
      end

      assert {:error, _error} =
               CMS.update_form_field(cv, %{field_type: :string}, authorize?: false)

      assert {:error, _error} =
               CMS.update_form_field(note, %{field_type: :file}, authorize?: false)

      assert {:ok, _field} = CMS.update_form_field(cv, %{label: "Your CV"}, authorize?: false)
    end
  end
end
