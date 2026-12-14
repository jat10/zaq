defmodule ZaqWeb.PreviewContentTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias ZaqWeb.Live.BO.AI.FilePreviewData

  property "authorized text formatting preserves UTF-8 bytes without selecting a source" do
    check all(content <- string(:printable, max_length: 256)) do
      assert {:ok, preview} =
               FilePreviewData.from_content(
                 %{filename: "source.txt", content_type: "text/plain", content: content},
                 "/bo/chat/attachments/c/m/0"
               )

      assert preview.kind == :text
      assert preview.content == content
      assert preview.file_size == byte_size(content)
      assert preview.raw_url == "/bo/chat/attachments/c/m/0"
    end
  end

  test "shared markdown sanitizer and representation MIME remain authoritative" do
    assert {:ok, markdown} =
             FilePreviewData.from_content(
               %{
                 filename: "source.md",
                 content_type: "text/markdown",
                 content: "# Header\n<script>alert(1)</script>"
               },
               nil
             )

    assert markdown.kind == :markdown
    assert markdown.rendered_html =~ "Header"
    refute markdown.rendered_html =~ "<script"

    assert {:ok, pdf} =
             FilePreviewData.from_content(
               %{
                 filename: "native.docx",
                 content_type: "application/pdf",
                 content: nil,
                 size: 42
               },
               "/bo/chat/attachments/c/m/0?preview=1"
             )

    assert pdf.kind == :pdf
    assert pdf.ext == ".pdf"
    assert pdf.file_size == 42
    assert pdf.content == nil
  end

  test "media classification agrees with deferred rendering for every supported representation" do
    for {mime, kind} <- [
          {"application/pdf", :pdf},
          {"image/png", :image},
          {"image/jpeg", :image},
          {"image/gif", :image},
          {"image/webp", :image}
        ] do
      assert FilePreviewData.media_preview?(mime)

      assert {:ok, preview} =
               FilePreviewData.from_content(
                 %{filename: "original.docx", content_type: mime, content: nil},
                 "/authorized?preview=1"
               )

      assert preview.kind == kind
      assert preview.raw_url == "/authorized?preview=1"
    end

    for mime <- [
          "text/plain",
          "text/markdown",
          "text/html",
          "image/svg+xml",
          "application/octet-stream",
          nil,
          "application/pdf; charset=utf-8"
        ] do
      refute FilePreviewData.media_preview?(mime)
    end
  end

  test "converted text uses representation MIME and still requires valid content" do
    assert {:ok, preview} =
             FilePreviewData.from_content(
               %{
                 filename: "original.docx",
                 content_type: "text/markdown",
                 content: "# Converted"
               },
               nil
             )

    assert preview.kind == :markdown
    assert preview.rendered_html =~ "Converted"

    assert {:error, :preview_unavailable} =
             FilePreviewData.from_content(
               %{filename: "original.docx", content_type: "text/markdown", content: nil},
               nil
             )
  end

  test "malformed or absent text cannot crash the preview renderer" do
    for input <- [
          %{},
          %{filename: "a.txt", content_type: "text/plain", content: <<255>>},
          %{filename: "a.txt", content_type: "text/plain", content: nil}
        ] do
      assert {:error, :preview_unavailable} = FilePreviewData.from_content(input, nil)
    end
  end
end
