defmodule KilnCMS.StorageTest do
  @moduledoc false
  # async: false — these tests mutate the global Storage.Local config (root).
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Storage

  setup do
    root = Path.join(System.tmp_dir!(), "kiln_storage_#{System.unique_integer([:positive])}")

    private_root =
      Path.join(System.tmp_dir!(), "kiln_storage_priv_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    File.mkdir_p!(private_root)

    Application.put_env(:kiln_cms, KilnCMS.Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(private_root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)

    %{root: root, private_root: private_root}
  end

  defp tmp_source(contents) do
    path = Path.join(System.tmp_dir!(), "src_#{System.unique_integer([:positive])}")
    File.write!(path, contents)
    path
  end

  defmodule BareRangeAdapter do
    @moduledoc false
    # An adapter that answers `fetch_range/3` with whatever the function in
    # the app env returns for `first`: the shapes an operator's own adapter
    # may legally send.
    def fetch_range(_key, first, _last),
      do: Application.fetch_env!(:kiln_cms, __MODULE__).(first)
  end

  # Installs `BareRangeAdapter` as the storage adapter for this test.
  defp bare_adapter(answer) do
    previous = Application.fetch_env(:kiln_cms, KilnCMS.Storage)
    Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: BareRangeAdapter)
    Application.put_env(:kiln_cms, BareRangeAdapter, answer)

    on_exit(fn ->
      Application.delete_env(:kiln_cms, BareRangeAdapter)

      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, KilnCMS.Storage, value)
        :error -> Application.delete_env(:kiln_cms, KilnCMS.Storage)
      end
    end)
  end

  test "generate_key keeps the lowercased extension and is unique" do
    key = Storage.generate_key("Photo.JPG")
    assert String.ends_with?(key, ".jpg")
    assert Storage.generate_key("Photo.JPG") != Storage.generate_key("Photo.JPG")
  end

  test "store writes the file and url points at it", %{root: root} do
    src = tmp_source("hello")
    key = Storage.generate_key("a.txt")

    assert {:ok, ^key} = Storage.store(key, src)
    assert File.read!(Path.join(root, key)) == "hello"
    assert Storage.url(key) == "/uploads/#{key}"
  end

  test "store rejects keys that would escape the storage root" do
    src = tmp_source("x")
    assert {:error, :invalid_key} = Storage.store("../escape.txt", src)
    assert {:error, :invalid_key} = Storage.store("sub/dir.txt", src)
  end

  test "fetch reads the stored bytes back, and errors for a missing/unsafe key" do
    key = Storage.generate_key("c.txt")
    {:ok, _} = Storage.store(key, tmp_source("the-bytes"))

    assert {:ok, "the-bytes"} = Storage.fetch(key)
    assert {:error, :enoent} = Storage.fetch(Storage.generate_key("missing.txt"))
    assert {:error, :invalid_key} = Storage.fetch("../escape.txt")
  end

  test "delete removes the file and is idempotent", %{root: root} do
    src = tmp_source("x")
    key = Storage.generate_key("b.txt")
    {:ok, _} = Storage.store(key, src)
    assert File.exists?(Path.join(root, key))

    assert :ok = Storage.delete(key)
    refute File.exists?(Path.join(root, key))
    # Deleting a missing blob is still :ok.
    assert :ok = Storage.delete(key)
  end

  describe "private storage (#481)" do
    test "the Local adapter is always available", %{} do
      assert Storage.private_available?() == true
    end

    test "store_private writes under the SEPARATE private root, not the public one", %{
      root: root,
      private_root: private_root
    } do
      src = tmp_source("secret")
      key = Storage.generate_key("doc.pdf")

      assert {:ok, ^key} = Storage.store_private(key, src)
      assert File.read!(Path.join(private_root, key)) == "secret"
      refute File.exists?(Path.join(root, key))
    end

    test "fetch_private reads the stored bytes back, and errors for a missing/unsafe key" do
      key = Storage.generate_key("doc.pdf")
      {:ok, _} = Storage.store_private(key, tmp_source("private-bytes"))

      assert {:ok, "private-bytes"} = Storage.fetch_private(key)
      assert {:error, :enoent} = Storage.fetch_private(Storage.generate_key("missing.pdf"))
      assert {:error, :invalid_key} = Storage.fetch_private("../escape.pdf")
    end

    test "a public fetch can't read a private blob, and vice versa" do
      key = Storage.generate_key("doc.pdf")
      {:ok, _} = Storage.store_private(key, tmp_source("private-bytes"))

      assert {:error, :enoent} = Storage.fetch(key)
    end

    test "delete_private removes the file and is idempotent", %{private_root: private_root} do
      src = tmp_source("x")
      key = Storage.generate_key("doc.pdf")
      {:ok, _} = Storage.store_private(key, src)
      assert File.exists?(Path.join(private_root, key))

      assert :ok = Storage.delete_private(key)
      refute File.exists?(Path.join(private_root, key))
      assert :ok = Storage.delete_private(key)
    end
  end

  describe "ranged reads (#494)" do
    @body "0123456789"

    setup do
      key = Storage.generate_key("clip.mp4")
      {:ok, ^key} = Storage.store(key, tmp_source(@body))
      %{key: key}
    end

    test "reads a bounded slice and reports the blob's true total", %{key: key} do
      assert {:ok, %{bytes: "234", first: 2, last: 4, total: 10}} =
               Storage.fetch_range(key, 2, 4)
    end

    test "an :eof range runs to the end", %{key: key} do
      assert {:ok, %{bytes: "789", first: 7, last: 9, total: 10}} =
               Storage.fetch_range(key, 7, :eof)
    end

    test "a last past the end is clamped to the final byte", %{key: key} do
      assert {:ok, %{bytes: "89", last: 9, total: 10}} = Storage.fetch_range(key, 8, 500)
    end

    test "a first at or past the end is unsatisfiable, not an empty read", %{key: key} do
      # The total rides along in the error: RFC 9110 requires a 416 response to
      # state the resource's real length, and this is the only layer that knows.
      assert {:error, {:range_not_satisfiable, 10}} = Storage.fetch_range(key, 10, :eof)
      assert {:error, {:range_not_satisfiable, 10}} = Storage.fetch_range(key, 99, 200)
    end

    test "an empty blob has no satisfiable range at all" do
      key = Storage.generate_key("empty.mp4")
      {:ok, ^key} = Storage.store(key, tmp_source(""))

      assert {:error, {:range_not_satisfiable, 0}} = Storage.fetch_range(key, 0, :eof)
    end

    test "a missing or traversing key errors rather than reading something else" do
      assert {:error, :enoent} = Storage.fetch_range(Storage.generate_key("gone.mp4"), 0, :eof)
      assert {:error, :invalid_key} = Storage.fetch_range("../escape.mp4", 0, :eof)
    end

    test "copy_to_file streams a blob to disk without materializing it whole", %{key: key} do
      dest = Path.join(System.tmp_dir!(), "copy_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(dest) end)

      assert :ok = Storage.copy_to_file(key, dest)
      assert File.read!(dest) == @body
    end

    test "copy_to_file writes an empty file for an empty blob rather than erroring" do
      key = Storage.generate_key("empty.mp4")
      {:ok, ^key} = Storage.store(key, tmp_source(""))
      dest = Path.join(System.tmp_dir!(), "copy_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(dest) end)

      assert :ok = Storage.copy_to_file(key, dest)
      assert File.read!(dest) == ""
    end

    # #3069: an empty blob is `{:range_not_satisfiable, 0}`, which an adapter
    # answers only once it knows the blob is empty. A bare
    # `:range_not_satisfiable` is not proof of that, even at offset 0: a
    # spurious 416 on a blob with bytes would otherwise copy as an empty file,
    # and the A/V strip would store it over the upload.
    test "copy_to_file fails on a bare unsatisfiable range at offset 0" do
      bare_adapter(fn _first -> {:error, :range_not_satisfiable} end)
      dest = Path.join(System.tmp_dir!(), "copy_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(dest) end)

      assert {:error, :range_not_satisfiable} = Storage.copy_to_file("empty.mp4", dest)
    end

    test "copy_to_file fails on a bare unsatisfiable range after the first chunk" do
      bare_adapter(fn
        0 -> {:ok, %{bytes: "0123", first: 0, last: 3, total: 10}}
        _first -> {:error, :range_not_satisfiable}
      end)

      dest = Path.join(System.tmp_dir!(), "copy_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(dest) end)

      assert {:error, :range_not_satisfiable} = Storage.copy_to_file("shrank.mp4", dest)
    end

    test "copy_to_file spans several chunks for a blob larger than the chunk size" do
      # 20 MB against an 8 MB chunk: three reads, so the loop's offset
      # arithmetic is exercised rather than short-circuited by a single read.
      body = :binary.copy("ab", 10_485_760)
      key = Storage.generate_key("big.mp4")
      {:ok, ^key} = Storage.store(key, tmp_source(body))
      dest = Path.join(System.tmp_dir!(), "copy_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(dest) end)

      assert :ok = Storage.copy_to_file(key, dest)
      assert File.stat!(dest).size == byte_size(body)
      assert File.read!(dest) == body
    end

    test "copy_to_file reads a gated blob only via the private store" do
      key = Storage.generate_key("gated.mp4")
      {:ok, ^key} = Storage.store_private(key, tmp_source(@body))
      dest = Path.join(System.tmp_dir!(), "copy_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(dest) end)

      assert :ok = Storage.copy_to_file(key, dest, private?: true)
      assert File.read!(dest) == @body
      assert {:error, _reason} = Storage.copy_to_file(key, dest)
    end

    test "private ranged reads work the same, and the two stores stay separate" do
      key = Storage.generate_key("gated.mp4")
      {:ok, ^key} = Storage.store_private(key, tmp_source(@body))

      assert {:ok, %{bytes: "012", total: 10}} = Storage.fetch_private_range(key, 0, 2)
      # The public reader must not reach a private blob, ranged or not.
      assert {:error, :enoent} = Storage.fetch_range(key, 0, 2)
    end
  end

  describe "missing/3 (#3295)" do
    # The media workers complete a job only on `:object`; the derive sweep
    # skips a store on `:store`.
    defp http_404(body), do: {:http_error, 404, %{status_code: 404, body: body}}

    test "tells a missing object from a missing bucket, and says when it can't" do
      xml = &~s(<?xml version="1.0"?>\n<Error><Code>#{&1}</Code><Key>a.png</Key></Error>)

      assert Storage.missing(http_404(xml.("NoSuchKey")), nil, :public) == :object
      assert Storage.missing(http_404(xml.("NoSuchBucket")), nil, :public) == :store
      assert Storage.missing(http_404(""), nil, :public) == :unclear
      assert Storage.missing(http_404("<html>NoSuchKey</html>"), nil, :public) == :unclear
      assert Storage.missing({:http_error, 404, %{}}, nil, :public) == :unclear
      assert Storage.missing(:not_found, nil, :public) == :object

      for reason <- [:timeout, :eio, {:http_error, 403, %{body: xml.("NoSuchKey")}}] do
        assert Storage.missing(reason, nil, :public) == nil
      end
    end

    test "a Local directory that is missing or empty is a missing store",
         %{root: root, private_root: private_root} do
      # As boot's probe and a volume's own file system leave them.
      File.write!(Path.join(root, ".kiln-write-probe"), "")
      File.mkdir_p!(Path.join(root, "lost+found"))
      assert Storage.missing(:enoent, nil, :public) == :store

      # Each copy has its own directory.
      File.write!(Path.join(private_root, "a.pdf"), "x")
      assert Storage.missing(:enoent, nil, :public) == :store
      assert Storage.missing(:enoent, nil, :private) == :object

      File.write!(Path.join(root, "a.png"), "x")
      assert Storage.missing(:enoent, nil, :public) == :object

      File.rm_rf!(root)
      assert Storage.missing(:enoent, nil, :public) == :store
    end

    test ":enoent is about the operator's Local directory only", %{root: root} do
      File.write!(Path.join(root, "a.png"), "x")
      operators = %{image_backend: nil, storage_profile_id: nil}
      sites = %{operators | storage_profile_id: Ecto.UUID.generate()}
      backends = %{operators | image_backend: "nobody"}
      target = %Storage.BackendTarget{name: "nobody", module: Nobody}

      assert Storage.missing(:enoent, operators, :public) == :object
      assert Storage.missing(:enoent, sites, :public) == nil

      # A backend promises `:not_found` for an image that is gone, nothing else.
      for at <- [backends, target] do
        assert Storage.missing(:not_found, at, :public) == :object
        assert Storage.missing(:enoent, at, :public) == nil
        assert Storage.missing(http_404("<Code>NoSuchKey</Code>"), at, :public) == nil
      end

      # Another adapter's `:enoent` has no documented meaning.
      bare_adapter(fn _first -> {:error, :enoent} end)
      assert Storage.missing(:enoent, operators, :public) == :unclear
      assert Storage.missing(:not_found, operators, :public) == :object
    end
  end

  describe "copy_to_file/3 when the copy itself fails (#3295)" do
    test "says so, rather than that the blob is gone" do
      key = Storage.generate_key("a.txt")
      {:ok, ^key} = Storage.store(key, tmp_source("bytes"))
      dest = Path.join([System.tmp_dir!(), "no-such-#{System.unique_integer([:positive])}", "f"])

      assert {:error, {:temp_file, :enoent} = reason} = Storage.copy_to_file(key, dest)
      refute Storage.not_found?(reason)
      assert Storage.missing(reason, nil, :public) == nil
    end
  end

  describe "not_found?/1 (#3066)" do
    # The A/V strip completes its job only on these; everything else is
    # retried. A shape moving between the two lists is a behaviour change.
    test "only a definite miss is not-found" do
      for reason <- [:enoent, :not_found, {:http_error, 404, %{status_code: 404, body: ""}}] do
        assert Storage.not_found?(reason), inspect(reason)
      end

      for reason <- [
            :timeout,
            :eio,
            :invalid_key,
            :private_storage_not_configured,
            :private_unsupported,
            :range_not_satisfiable,
            {:http_error, 403, %{status_code: 403, body: ""}},
            {:http_error, 500, %{status_code: 500, body: ""}},
            {:site_storage, :not_found},
            {:image_backend, :not_found},
            %{reason: :econnrefused}
          ] do
        refute Storage.not_found?(reason), inspect(reason)
      end
    end
  end

  describe "describe/2 (#3295)" do
    test "names the store the row records and which copy is meant" do
      id = Ecto.UUID.generate()
      org_id = Ecto.UUID.generate()
      item = %{image_backend: nil, storage_profile_id: nil, org_id: org_id}

      assert Storage.describe(item) == "the operator's store, public copy"
      assert Storage.describe(item, :private) == "the operator's store, private copy"

      # A profile that no longer resolves is still named.
      site = Storage.describe(%{item | storage_profile_id: id}, :private)
      assert site =~ id
      assert site =~ org_id
      assert Storage.describe(%{item | image_backend: "gone"}) =~ ~s(image backend "gone")
    end
  end

  describe "check_writable/0 (#1529)" do
    test "creates missing directories and passes when both are writable", ctx do
      File.rm_rf!(ctx.root)
      File.rm_rf!(ctx.private_root)

      assert Storage.Local.check_writable() == :ok
      assert File.dir?(ctx.root) and File.dir?(ctx.private_root)
      # The probe cleans up after itself.
      assert File.ls!(ctx.root) == [] and File.ls!(ctx.private_root) == []
    end

    test "names the directory it cannot write to", ctx do
      # A root beneath a regular FILE fails whatever uid runs the suite — a
      # chmod'd directory would pass under root, which CI containers may be.
      blocker = Path.join(ctx.private_root, "not-a-dir")
      File.write!(blocker, "")
      unwritable = Path.join(blocker, "public")

      Application.put_env(:kiln_cms, Storage.Local,
        root: unwritable,
        private_root: ctx.private_root
      )

      assert {:error, ^unwritable, _reason} = Storage.Local.check_writable()
    end
  end
end
