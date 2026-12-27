defmodule KilnCMS.AntiVirusStub do
  @moduledoc """
  A `KilnCMS.AntiVirus` adapter with no daemon behind it: it answers what its
  config says, or calls the function given there.

      Application.put_env(:kiln_cms, KilnCMS.AntiVirus,
        adapter: KilnCMS.AntiVirusStub, host: "stub", scan: :clean)

  `:scan` is a result, or a function of the path. `:status` is a result.
  """
  @behaviour KilnCMS.AntiVirus

  @impl KilnCMS.AntiVirus
  def scan(path, config, _deadline) do
    case Keyword.fetch!(config, :scan) do
      fun when is_function(fun, 1) -> fun.(path)
      result -> result
    end
  end

  @impl KilnCMS.AntiVirus
  def status(config, _deadline), do: Keyword.fetch!(config, :status)
end
