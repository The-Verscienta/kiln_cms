defmodule KilnCMS.Accounts.OperatorSso.Extension do
  @moduledoc """
  A DSL extension with no sections and one transformer: a place to hang
  `KilnCMS.Accounts.OperatorSso.Transformer` off `KilnCMS.Accounts.User`
  (#4002).
  """

  use Spark.Dsl.Extension, transformers: [KilnCMS.Accounts.OperatorSso.Transformer]
end
