defmodule KilnCMS.CMS.FieldSchemaDeadlineConfigTest do
  @moduledoc """
  `KilnCMS.CMS.FieldSchema`'s default deadline comes from the application
  env, read on every check, and an explicit `deadline_ms:` still wins (#3617).
  """
  # async: false because the tests change the application env, which every
  # other test's schema check reads.
  use ExUnit.Case, async: false

  alias KilnCMS.CMS.FieldSchema

  setup do
    previous = Application.get_env(:kiln_cms, FieldSchema)
    on_exit(fn -> Application.put_env(:kiln_cms, FieldSchema, previous) end)
  end

  # Checking 200,000 items for uniqueness takes far longer than 1 ms.
  @slow_value Enum.to_list(1..200_000)
  @slow_schema %{"uniqueItems" => true}

  test "the configured deadline is the default" do
    Application.put_env(:kiln_cms, FieldSchema, deadline_ms: 1)

    assert FieldSchema.validate(@slow_value, @slow_schema) ==
             {:error, ["took too long to check against the schema"]}
  end

  test "an explicit deadline wins over the configured one" do
    Application.put_env(:kiln_cms, FieldSchema, deadline_ms: 1)

    assert FieldSchema.validate(%{"id" => 1}, %{"properties" => %{"id" => %{"minimum" => 3}}},
             deadline_ms: 30_000
           ) == {:error, ["/id: value 1 is lower than minimum 3"]}
  end
end
