defmodule Zaq.ChannelDeliveryFixturesTest do
  use Zaq.DataCase, async: true
  use ExUnitProperties

  import Zaq.ChannelDeliveryFixtures, only: [with_mattermost_file_limit: 1]

  alias Zaq.ConnectorConfig.FileSettings
  alias Zaq.Engine.ChannelConfig

  test "Mattermost fixture attributes persist with the declared required limit" do
    attrs = %{
      name: "Valid Mattermost fixture",
      provider: "mattermost",
      kind: "retrieval",
      url: "https://fixtures.example.test",
      token: "fixture-token",
      settings: %{"jido_chat" => %{"bot_user_id" => "fixture-bot"}}
    }

    assert {:error, changeset} =
             %ChannelConfig{} |> ChannelConfig.changeset(attrs) |> Repo.insert()

    assert FileSettings.errors(changeset) == %{
             "max_attachment_bytes" => "Required for file delivery"
           }

    assert {:ok, config} =
             %ChannelConfig{}
             |> ChannelConfig.changeset(with_mattermost_file_limit(attrs))
             |> Repo.insert()

    assert config.settings == %{
             "jido_chat" => %{"bot_user_id" => "fixture-bot"},
             "file_delivery" => %{"max_attachment_bytes" => 5_000_000}
           }

    assert Repo.reload!(config).settings == config.settings
  end

  property "fixture defaults preserve explicit file settings and unrelated settings" do
    check all(
            limit <- one_of([positive_integer(), member_of([nil, "", 0, -1])]),
            send_on_failure <- boolean()
          ) do
      attrs = %{
        provider: "mattermost",
        kind: "retrieval",
        settings: %{
          "jido_chat" => %{"bot_user_id" => "fixture-bot"},
          "file_delivery" => %{
            "max_attachment_bytes" => limit,
            "send_on_file_failure" => send_on_failure
          }
        }
      }

      assert with_mattermost_file_limit(attrs) == attrs
    end
  end

  test "explicit empty file settings and other providers remain unchanged" do
    for attrs <- [
          %{provider: "mattermost", kind: "retrieval", settings: %{"file_delivery" => %{}}},
          %{provider: "mattermost", kind: "data_source", settings: %{}},
          %{provider: "email:smtp", settings: %{}},
          %{provider: "web_widget"}
        ] do
      assert with_mattermost_file_limit(attrs) == attrs
    end
  end

  test "legacy stored Mattermost connectors still require an explicit limit on update" do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(
        with_mattermost_file_limit(%{
          name: "Legacy missing limit",
          provider: "mattermost",
          kind: "retrieval",
          url: "https://legacy.example.test",
          token: "fixture-token",
          enabled: false
        })
      )
      |> Repo.insert!()

    config = config |> Ecto.Changeset.change(settings: %{}) |> Repo.update!() |> Repo.reload!()

    assert {:error, changeset} =
             config |> ChannelConfig.changeset(%{name: "Rejected edit"}) |> Repo.update()

    assert FileSettings.errors(changeset) == %{
             "max_attachment_bytes" => "Required for file delivery"
           }

    assert Repo.reload!(config) == config
  end
end
