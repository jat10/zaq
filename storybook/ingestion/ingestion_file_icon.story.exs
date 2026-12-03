defmodule Storybook.Ingestion.IngestionFileIcon do
  use PhoenixStorybook.Story, :page
  use Phoenix.Component

  import ZaqWeb.Components.DesignSystem.IngestionFileIcon, only: [file_icon: 1]

  def description, do: "Shared ingestion/chat file icons with provider preference and local MIME/extension fallback."

  def render(assigns) do
    ~H"""
    <div style="padding: var(--zaq-scale-32); display: flex; flex-wrap: wrap; gap: var(--zaq-scale-16); align-items: center;">
      <.file_icon name="a.pdf" />
      <.file_icon name="b.md" />
      <.file_icon name="c.xlsx" />
      <.file_icon name="d.zip" />
      <.file_icon name="Google document" mime_type="application/vnd.google-apps.document" />
      <.file_icon name="Google sheet" mime_type="application/vnd.google-apps.spreadsheet" />
    </div>
    """
  end
end
