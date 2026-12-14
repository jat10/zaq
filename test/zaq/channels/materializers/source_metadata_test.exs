defmodule Zaq.Channels.Materializers.SourceMetadataTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance

  property "durable source metadata comes only from signed provider identity" do
    check all(
            provider <- member_of(["disk", "google_drive"]),
            id <- string(:alphanumeric, min_length: 1),
            config <- integer(1..100_000)
          ) do
      {:ok, record} =
        Provenance.seal(
          %Record{
            id: id,
            kind: :file,
            attributes: %{"materialization_source" => %{"locator" => %{"file_id" => "forged"}}}
          },
          %{provider: provider, config_id: config}
        )

      selected = DataSourceDocument.with_source_metadata(record)
      descriptor = Record.attachment_metadata(selected)

      assert {:ok, %{"provider" => ^provider, "config_id" => ^config, "file_id" => ^id}} =
               DataSourceDocument.source_locator(descriptor)

      refute Map.has_key?(descriptor, "materialization_handle")
    end
  end

  test "invalid or incomplete provenance cannot preserve supplied source hints" do
    for record <- [
          %Record{id: "file", kind: :file},
          elem(Provenance.seal(%Record{id: "file", kind: :file}), 1)
        ] do
      record = %{
        record
        | attributes:
            Map.put(record.attributes, "materialization_source", %{"file_id" => "forged"})
      }

      refute Map.has_key?(
               DataSourceDocument.with_source_metadata(record).attributes,
               "materialization_source"
             )
    end

    for locator <- [
          %{"provider" => "disk", "config_id" => "1", "file_id" => "file"},
          %{"provider" => "disk", "config_id" => 1, "file_id" => "file", "handle" => "capability"}
        ] do
      assert {:error, :invalid_materialization_source} =
               DataSourceDocument.source_locator(%{
                 "attributes" => %{
                   "materialization_source" => %{
                     "version" => 1,
                     "type" => "data_source_document",
                     "locator" => locator
                   }
                 }
               })
    end
  end
end
