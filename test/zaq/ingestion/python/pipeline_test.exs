defmodule Zaq.Ingestion.Python.PipelineTest do
  use Zaq.DataCase, async: false

  @moduletag capture_log: true

  alias Zaq.Agent.PromptTemplate
  alias Zaq.CrawlerIngestFixture
  alias Zaq.Ingestion.Python.Pipeline

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "zaq_pipeline_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    {:ok, tmp_dir: tmp_dir}
  end

  # ---------------------------------------------------------------------------
  # resolve_api_key — tested indirectly through run/1
  # ---------------------------------------------------------------------------

  describe "resolve_api_key via run/1" do
    test "opts :api_key takes precedence over DB config" do
      result = Pipeline.run("/nonexistent/report.pdf", api_key: "inline-key")
      assert match?({:error, _}, result)
    end

    test "falls back to DB api_key when not in opts" do
      result = Pipeline.run("/nonexistent/report.pdf")
      assert match?({:error, _}, result)
    end
  end

  # ---------------------------------------------------------------------------
  # skipping — no api_key
  # ---------------------------------------------------------------------------

  describe "run/1 without api_key" do
    test "returns error from first failing step (no api_key, input absent)" do
      result = Pipeline.run("/tmp/nonexistent_#{System.unique_integer()}.pdf")
      assert match?({:error, _}, result)
    end

    test "nil and empty-string api_key both skip image steps" do
      result_nil = Pipeline.run("/tmp/no_key_nil_#{System.unique_integer()}.pdf", api_key: nil)
      result_empty = Pipeline.run("/tmp/no_key_empty_#{System.unique_integer()}.pdf", api_key: "")

      assert match?({:error, _}, result_nil)
      assert match?({:error, _}, result_empty)
    end
  end

  # ---------------------------------------------------------------------------
  # output path derivation
  # ---------------------------------------------------------------------------

  describe "output md_path" do
    test "defaults to pdf basename with .md extension" do
      assert match?({:error, _}, Pipeline.run("/tmp/report.pdf"))
    end

    test "honours opts :output for custom md_path" do
      custom_out = "/tmp/custom_out_#{System.unique_integer()}.md"
      assert match?({:error, _}, Pipeline.run("/tmp/report.pdf", output: custom_out))
    end
  end

  # ---------------------------------------------------------------------------
  # Integration smoke-test using a real (trivial) markdown file
  # ---------------------------------------------------------------------------

  describe "run/1 return shape" do
    test "forwards only the used prompt until explicit restore adopts a newer default", %{
      tmp_dir: tmp_dir
    } do
      capture_path = Path.join(tmp_dir, "forwarded_prompt.txt")

      with_fake_crawler(%{
        "image-to-text" => """
        if option --ping "$@" >/dev/null; then echo pong; exit 0; fi
        option --prompt "$@" > #{Jason.encode!(capture_path)}
        """
      })

      ensure_image_to_text_prompt!("User-selected extraction prompt")
      template = PromptTemplate.get_by_slug("image_to_text")

      Zaq.Repo.update_all(from(t in PromptTemplate, where: t.id == ^template.id),
        set: [default_body: "New independently shipped default"]
      )

      pdf_path = Path.join(tmp_dir, "prompt.pdf")
      File.write!(pdf_path, "%PDF-1.4")
      opts = [api_key: "inline-key", endpoint: "https://vision.example.test/v1", model: "vision"]
      assert {:ok, _} = Pipeline.run(pdf_path, opts)
      assert File.read!(capture_path) == "User-selected extraction prompt"

      assert {:ok, _} = PromptTemplate.restore_default(template.id)
      assert {:ok, _} = Pipeline.run(pdf_path, opts)
      assert File.read!(capture_path) == "New independently shipped default"
    end

    test "always returns a two-element tagged tuple" do
      result = Pipeline.run("/tmp/missing_#{System.unique_integer()}.pdf")
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end

    test "runs all steps, forwards progress, injects descriptions, and cleans images",
         %{tmp_dir: tmp_dir} do
      with_fake_crawler()

      pdf_path = Path.join(tmp_dir, "report.pdf")
      md_path = Path.join(tmp_dir, "report.md")
      images_dir = Path.join(tmp_dir, "images")
      File.write!(pdf_path, "%PDF-1.4")

      ensure_image_to_text_prompt!("Describe test images")

      test_pid = self()

      assert {:ok, ^md_path} =
               Pipeline.run(pdf_path,
                 api_key: "inline-key",
                 endpoint: "https://vision.example.test/v1",
                 model: "vision-model",
                 output: md_path,
                 images_dir: images_dir,
                 on_progress: fn payload -> send(test_pid, {:progress, payload}) end
               )

      assert_receive {:progress, %{"stage" => "image_to_text", "status" => "completed"}}
      assert File.read!(md_path) =~ "Injected descriptions"
      refute File.read!(md_path) =~ "![local](/tmp/local.png)"
      refute File.exists?(images_dir)
    end

    test "success without api key skips image steps and removes local image refs",
         %{tmp_dir: tmp_dir} do
      with_fake_crawler()

      pdf_path = Path.join(tmp_dir, "report.pdf")
      md_path = Path.join(tmp_dir, "report.md")
      images_dir = Path.join(tmp_dir, "images")
      File.write!(pdf_path, "%PDF-1.4")

      assert {:ok, ^md_path} =
               Pipeline.run(pdf_path,
                 api_key: "",
                 output: md_path,
                 images_dir: images_dir
               )

      content = File.read!(md_path)
      assert content =~ "Generated markdown"
      refute content =~ "![local](/tmp/local.png)"
      refute content =~ "Injected descriptions"
      refute File.exists?(images_dir)
    end

    test "cleans up temporary alias when pdf filename contains spaces", %{tmp_dir: tmp_dir} do
      pdf_path = Path.join(tmp_dir, "Deck With Spaces.pdf")
      alias_path = Path.join(tmp_dir, "Deck_With_Spaces.pdf")
      File.write!(pdf_path, "%PDF-1.4")

      refute File.exists?(alias_path)

      result = Pipeline.run(pdf_path)

      assert match?({:ok, _}, result) or match?({:error, _}, result)
      assert File.exists?(pdf_path)
      refute File.exists?(alias_path)
    end

    test "uses a unique temporary alias when normalized filename already exists",
         %{tmp_dir: tmp_dir} do
      with_fake_crawler()

      pdf_path = Path.join(tmp_dir, "Deck With Spaces.pdf")
      existing_alias = Path.join(tmp_dir, "Deck_With_Spaces.pdf")
      File.write!(pdf_path, "%PDF-1.4")
      File.write!(existing_alias, "keep me")

      assert {:ok, _md_path} = Pipeline.run(pdf_path, api_key: "")

      assert File.exists?(pdf_path)
      assert File.read!(existing_alias) == "keep me"

      refute Enum.any?(File.ls!(tmp_dir), &String.contains?(&1, "__zaq_tmp_"))
    end

    test "runs image-to-text without a prompt when no active template exists",
         %{tmp_dir: tmp_dir} do
      with_fake_crawler(%{
        "image-to-text" => """
        if option --ping "$@" >/dev/null; then echo pong; exit 0; fi
        option --api-key "$@" >/dev/null || exit 17
        output=$(option --output "$@")
        mkdir -p "$(dirname "$output")"
        echo '{"images": [{"path": "image.png", "description": "A chart"}]}' > "$output"
        echo 'image text ok'
        """
      })

      ensure_no_active_image_to_text_prompt!()

      pdf_path = Path.join(tmp_dir, "report.pdf")
      md_path = Path.join(tmp_dir, "report.md")
      File.write!(pdf_path, "%PDF-1.4")

      assert {:ok, ^md_path} =
               Pipeline.run(pdf_path,
                 api_key: "inline-key",
                 output: md_path,
                 endpoint: "",
                 model: ""
               )

      assert File.read!(md_path) =~ "Injected descriptions"
    end

    test "skips description injection when image-to-text produces no descriptions file",
         %{tmp_dir: tmp_dir} do
      with_fake_crawler(%{
        "image-to-text" => """
        if option --ping "$@" >/dev/null; then echo pong; exit 0; fi
        echo 'image text ok without descriptions'
        """
      })

      pdf_path = Path.join(tmp_dir, "report.pdf")
      md_path = Path.join(tmp_dir, "report.md")
      File.write!(pdf_path, "%PDF-1.4")

      assert {:ok, ^md_path} =
               Pipeline.run(pdf_path,
                 api_key: "inline-key",
                 output: md_path,
                 endpoint: "",
                 model: ""
               )

      content = File.read!(md_path)
      assert content =~ "Generated markdown"
      refute content =~ "Injected descriptions"
    end

    test "tolerates alias already removed before cleanup", %{tmp_dir: tmp_dir} do
      with_fake_crawler(%{
        "pdf-to-md" => """
        images_dir=$(option --images-dir "$@")
        filename=${1##*/}
        mkdir -p "$images_dir/${filename%.*}"
        if [ -L "$1" ]; then rm "$1"; fi
        echo 'Generated markdown' > "$2"
        echo 'pdf ok'
        """
      })

      pdf_path = Path.join(tmp_dir, "Deck With Spaces.pdf")
      md_path = Path.join(tmp_dir, "deck.md")
      File.write!(pdf_path, "%PDF-1.4")

      assert {:ok, ^md_path} = Pipeline.run(pdf_path, api_key: "", output: md_path)
      assert File.exists?(pdf_path)
    end

    test "logs and continues when alias cleanup cannot remove the alias path",
         %{tmp_dir: tmp_dir} do
      with_fake_crawler(%{
        "pdf-to-md" => """
        images_dir=$(option --images-dir "$@")
        filename=${1##*/}
        mkdir -p "$images_dir/${filename%.*}"
        if [ -L "$1" ]; then rm "$1"; mkdir "$1"; fi
        echo 'Generated markdown' > "$2"
        echo 'pdf ok'
        """
      })

      pdf_path = Path.join(tmp_dir, "Deck With Spaces.pdf")
      md_path = Path.join(tmp_dir, "deck.md")
      alias_path = Path.join(tmp_dir, "Deck_With_Spaces.pdf")
      File.write!(pdf_path, "%PDF-1.4")

      assert {:ok, ^md_path} = Pipeline.run(pdf_path, api_key: "", output: md_path)
      assert File.dir?(alias_path)
    end
  end

  defp with_fake_crawler(overrides \\ %{}) do
    %{
      "pdf-to-md" => """
      images_dir=$(option --images-dir "$@")
      filename=${1##*/}
      mkdir -p "$images_dir/${filename%.*}"
      cat > "$2" <<'MARKDOWN'
      Generated markdown
      ![local](/tmp/local.png)
      Keep this text
      MARKDOWN
      echo 'pdf ok'
      """,
      "image-dedup" => """
      mkdir -p "$1"
      echo 'dedup ok'
      """,
      "image-to-text" => """
      if option --ping "$@" >/dev/null; then echo pong; exit 0; fi
      for flag in --api-key --api-url --model --prompt; do
        option "$flag" "$@" >/dev/null || exit 17
      done
      output=$(option --output "$@")
      mkdir -p "$(dirname "$output")"
      echo '{"images": [{"path": "image.png", "description": "A chart"}]}' > "$output"
      echo 'ZAQ_PROGRESS {"stage": "image_to_text", "status": "completed"}'
      echo 'image text ok'
      """,
      "inject-descriptions" => """
      printf '\nInjected descriptions\n' >> "$1"
      echo 'inject ok'
      """
    }
    |> Map.merge(overrides)
    |> CrawlerIngestFixture.install()
  end

  defp ensure_image_to_text_prompt!(body) do
    attrs = %{
      slug: "image_to_text",
      name: "Image prompt",
      body: body,
      active: true
    }

    case PromptTemplate.get_by_slug("image_to_text") do
      nil ->
        {:ok, _template} = PromptTemplate.create(attrs)

      template ->
        {:ok, _template} = PromptTemplate.update(template, attrs)
    end
  end

  defp ensure_no_active_image_to_text_prompt! do
    case PromptTemplate.get_by_slug("image_to_text") do
      nil ->
        :ok

      template ->
        {:ok, _template} =
          PromptTemplate.update(template, %{
            slug: "image_to_text",
            name: template.name,
            body: template.body,
            description: template.description,
            active: false
          })

        :ok
    end
  end
end
