defmodule Zaq.TestSupport.TranscriptionFixture do
  @moduledoc false

  alias Zaq.Channels.DiskBridge
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Repo
  alias Zaq.Storage.VolumeConfig
  alias Zaq.System
  alias Zaq.System.ImageToTextConfig
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.OpenAIStub

  @image_model "gpt-4.1-mini"
  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
       )
  @jpeg Base.decode64!(
          "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q=="
        )

  defmodule LocalRouter do
    @moduledoc false
    def dispatch(event) do
      Zaq.NodeRouter.dispatch(event, %{
        current_node_fn: fn -> node() end,
        node_list_fn: fn -> [] end
      })
    end
  end

  def disk_record!(content \\ <<0, 0, 0, 20, "ftypM4A ", 255, 0>>, name \\ "note.m4a") do
    directory = "transcription-#{Ecto.UUID.generate()}"
    root = Path.join(VolumeConfig.base_path(), directory)
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(root) end)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: directory,
        provider: "disk",
        kind: "data_source",
        enabled: true,
        settings: %{"volumes" => [%{"name" => "audio", "path" => directory}]}
      })
      |> Repo.insert!()

    context = %{skip_permissions: true, node_router: LocalRouter}

    {:ok, %{record: record}} =
      DiskBridge.get_file(config, %{"file_id" => "audio/#{name}"}, context)

    {record, context}
  end

  def configure!(handler, test_pid, selection \\ {"openai", "whisper-1"}) do
    {provider, model} = selection
    {_pid, endpoint} = OpenAIStub.start!(handler, test_pid)

    credential =
      SystemConfigFixtures.ai_credential_fixture(%{
        provider: provider,
        endpoint: endpoint,
        api_key: "test-transcription-key"
      })

    {:ok, _} =
      System.save_transcription_model_config(%{credential_id: credential.id, model: model})

    credential
  end

  def image_bytes(:png), do: @png
  def image_bytes(:jpeg), do: @jpeg

  def signed_disk_record!(bytes, name) do
    {record, _context} = disk_record!(bytes, name)

    {:ok, signed} =
      Provenance.seal(record, Map.take(record.attributes, ["provider", "config_id"]))

    signed
  end

  def observe_calls({module, _function, _arity} = mfa) do
    Code.ensure_loaded!(module)
    :erlang.trace_pattern(mfa, true, [:call_count])
    ExUnit.Callbacks.on_exit(fn -> :erlang.trace_pattern(mfa, false, [:call_count]) end)
    mfa
  end

  def image_record(format, name) do
    %Record{
      id: Ecto.UUID.generate(),
      kind: :file,
      name: name,
      mime_type: "image/#{format}",
      content: Base.encode64(image_bytes(format)),
      attributes: %{"encoding" => "base64"}
    }
  end

  def configure_image!(response, test_pid, credential_attrs \\ %{})

  def configure_image!(text, test_pid, credential_attrs) when is_binary(text) do
    configure_image!(fn _, _ -> {200, image_response(text)} end, test_pid, credential_attrs)
  end

  def configure_image!(handler, test_pid, credential_attrs) do
    {_pid, endpoint} = OpenAIStub.start!(handler, test_pid)

    credential =
      %{provider: "openai", endpoint: endpoint, api_key: "test-vision-key"}
      |> Map.merge(credential_attrs)
      |> SystemConfigFixtures.ai_credential_fixture()

    changeset =
      ImageToTextConfig.changeset(%ImageToTextConfig{}, %{
        credential_id: credential.id,
        model: @image_model
      })

    {:ok, _} = System.save_image_to_text_config(changeset)
    credential
  end

  def image_response(text) when is_binary(text),
    do: image_response(%{type: "output_text", text: text})

  def image_response(content) when is_map(content) do
    %{
      id: "resp_image",
      model: @image_model,
      object: "response",
      status: "completed",
      output: [%{type: "message", role: "assistant", content: [content]}]
    }
  end
end
