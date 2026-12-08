defmodule KilnCMSWeb.BuildFingerprintTest do
  @moduledoc "The build fingerprint the HTML delivery ETag names (#2463)."
  # async: false — loads applications and recomputes the VM-global
  # fingerprint, which every HTML request in another test reads.
  use ExUnit.Case, async: false

  alias KilnCMSWeb.BuildFingerprint

  @apps [{:kiln_cms, ~c"1.8.0"}, {:phoenix, ~c"1.8.1"}]
  @modules [{KilnCMS.A, <<1::128>>}, {KilnCMS.B, <<2::128>>}]

  describe "compute/3" do
    test "is deterministic and ignores the order its inputs arrive in" do
      value = BuildFingerprint.compute(@apps, @modules, "manifest")

      assert value =~ ~r/^[0-9a-f]{16}$/
      assert BuildFingerprint.compute(@apps, @modules, "manifest") == value

      assert BuildFingerprint.compute(Enum.reverse(@apps), Enum.reverse(@modules), "manifest") ==
               value
    end

    test "moves with an application version, a module's code, or the asset manifest" do
      value = BuildFingerprint.compute(@apps, @modules, "manifest")

      bumped = List.keyreplace(@apps, :phoenix, 0, {:phoenix, ~c"1.8.2"})
      recompiled = List.keyreplace(@modules, KilnCMS.B, 0, {KilnCMS.B, <<3::128>>})

      for other <- [
            BuildFingerprint.compute(bumped, @modules, "manifest"),
            BuildFingerprint.compute(@apps, recompiled, "manifest"),
            BuildFingerprint.compute(@apps, @modules, "other manifest"),
            BuildFingerprint.compute(@apps, @modules, nil)
          ] do
        refute other == value
      end
    end
  end

  # Recompute from scratch, as a fresh node would, and put back what was there.
  defp recompute do
    BuildFingerprint.reset()
    BuildFingerprint.fingerprint()
  end

  # A compile running beside the suite removes a module's beam file while it
  # recompiles it, and may leave it half-written for a moment, so a module not
  # loaded yet is retried for up to `tries` × 100 ms. Loaded once, it stays
  # loaded for the rest of the run, so only the first setup can wait.
  defp load(module, tries) do
    case Code.ensure_loaded(module) do
      {:error, _} when tries > 1 ->
        Process.sleep(100)
        load(module, tries - 1)

      result ->
        result
    end
  end

  describe "fingerprint/0" do
    setup do
      pinned = BuildFingerprint.fingerprint()
      on_exit(fn -> BuildFingerprint.put(pinned) end)

      # #3525, #3634: a loaded module's MD5 comes from the code the VM runs, a
      # module not loaded yet from its beam file. A full run is long enough
      # for something to rewrite `_build/test` (a `MIX_ENV=test mix compile`
      # beside it, or the fresh `mix` that `Mix.Tasks.Kiln.Reporting.SqlTest`
      # starts), so load every covered module first, as a release does at
      # boot, and nothing below reads a beam file. The baseline is then
      # computed now rather than taken from boot, when some were not loaded.
      for app <- BuildFingerprint.covered_apps(),
          module <- Application.spec(app, :modules) || [] do
        assert {:module, ^module} = load(module, 300)
      end

      %{original: recompute()}
    end

    test "is 16 hex characters and the same on every call", %{original: original} do
      assert original =~ ~r/^[0-9a-f]{16}$/
      assert BuildFingerprint.fingerprint() == original
      assert recompute() == original
    end

    test "concurrent first callers all get the one value" do
      BuildFingerprint.reset()

      values =
        1..8
        |> Enum.map(fn _ -> Task.async(&BuildFingerprint.fingerprint/0) end)
        |> Enum.map(&Task.await(&1, 30_000))

      assert [_one] = Enum.uniq(values)
    end

    test "an unrelated application loaded later does not move it", %{original: original} do
      app = :"kiln_fingerprint_late_#{System.unique_integer([:positive])}"

      spec = [
        description: ~c"test",
        vsn: ~c"0.1.0",
        modules: [],
        registered: [],
        applications: [:kernel, :stdlib]
      ]

      :ok = :application.load({:application, app, spec})
      on_exit(fn -> Application.unload(app) end)

      assert recompute() == original
    end

    test "warm/0 fills it in" do
      BuildFingerprint.reset()
      assert BuildFingerprint.warm() == :ok
      assert :persistent_term.get({BuildFingerprint, :fingerprint}, nil) =~ ~r/^[0-9a-f]{16}$/
    end

    test "a loaded module is hashed as loaded, whatever its beam file now holds" do
      %{module: module, path: path} = overlay_with_probe()
      {:module, ^module} = :code.load_abs(String.to_charlist(Path.rootname(path)))
      original = recompute()

      # A compile beside the VM rewrites the file; the VM still runs v1.
      File.write!(path, probe_beam(module, 2))
      {:ok, {^module, on_disk}} = :beam_lib.md5(String.to_charlist(path))
      refute on_disk == module.module_info(:md5)

      assert recompute() == original
    end

    test "a module not loaded yet is hashed from its beam file" do
      %{module: module, path: path} = overlay_with_probe()
      original = recompute()

      File.write!(path, probe_beam(module, 2))

      refute recompute() == original
      assert :code.is_loaded(module) == false
    end
  end

  # An overlay application owning one probe module, whose v1 beam sits in a
  # temporary code path directory and is not loaded.
  defp overlay_with_probe do
    n = System.unique_integer([:positive])
    app = :"kiln_fingerprint_probe_app_#{n}"
    module = :"Elixir.KilnFingerprintProbe#{n}"
    dir = Path.join(System.tmp_dir!(), "kiln_fingerprint_probe_#{n}")
    path = Path.join(dir, "#{module}.beam")

    File.mkdir_p!(dir)
    File.write!(path, probe_beam(module, 1))
    true = :code.add_patha(String.to_charlist(dir))

    spec = [
      description: ~c"test",
      vsn: ~c"0.1.0",
      modules: [module],
      registered: [],
      applications: [:kernel, :stdlib, :kiln_cms]
    ]

    :ok = :application.load({:application, app, spec})

    on_exit(fn ->
      Application.unload(app)
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
      :code.del_path(String.to_charlist(dir))
      File.rm_rf!(dir)
    end)

    %{module: module, path: path}
  end

  # A minimal beam for the probe module whose one function returns `version`,
  # compiled from abstract forms so the compiler neither loads nor writes it.
  defp probe_beam(module, version) do
    forms = [
      {:attribute, 1, :module, module},
      {:attribute, 1, :export, [version: 0]},
      {:function, 1, :version, 0, [{:clause, 1, [], [], [{:integer, 1, version}]}]}
    ]

    {:ok, ^module, beam} = :compile.forms(forms, [])
    beam
  end

  describe "covered_apps/0" do
    test "is :kiln_cms and every loaded application built on it or on the plugin SDK" do
      overlay = :"kiln_fingerprint_overlay_#{System.unique_integer([:positive])}"
      plugin = :"kiln_fingerprint_plugin_#{System.unique_integer([:positive])}"
      unrelated = :"kiln_fingerprint_unrelated_#{System.unique_integer([:positive])}"

      for {app, deps} <- [{overlay, [:kiln_cms]}, {plugin, [:kiln_plugin]}, {unrelated, []}] do
        spec = [
          description: ~c"test",
          vsn: ~c"0.1.0",
          modules: [],
          registered: [],
          applications: [:kernel, :stdlib | deps]
        ]

        :ok = :application.load({:application, app, spec})
        on_exit(fn -> Application.unload(app) end)
      end

      covered = BuildFingerprint.covered_apps()

      assert :kiln_cms in covered
      assert overlay in covered
      assert plugin in covered
      refute unrelated in covered
    end
  end
end
