defmodule KilnCMS.CMS.TrashedWritesExtension do
  @moduledoc """
  A DSL extension with no sections and one verifier, a place to hang
  `KilnCMS.CMS.Verifiers.AllowTrashedWritesMarker` off every resource built
  with `use KilnCMS.CMS.Content` (#2530).
  """

  use Spark.Dsl.Extension,
    verifiers: [KilnCMS.CMS.Verifiers.AllowTrashedWritesMarker]
end
