defmodule ZaqWeb.Live.BO.AI.AIDiagnosticsLivePythonTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.CrawlerIngestFixture

  setup %{conn: conn} do
    user = user_fixture(%{username: "ai_diag_python_admin"})
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    %{conn: init_test_session(conn, %{user_id: user.id})}
  end

  test "image-to-text diagnostic reports a connected provider", %{conn: conn} do
    CrawlerIngestFixture.install(%{"image-to-text" => "option --ping \"$@\" >/dev/null"})
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")
    render_click(element(view, "button[phx-click='test_image_to_text']"))
    assert has_element?(view, "span", "connected")
    refute render(view) =~ "✗ error"
  end

  test "image-to-text diagnostic displays ping failure", %{conn: conn} do
    CrawlerIngestFixture.install(%{"image-to-text" => "echo PING_FAILED; exit 17"})
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")
    render_click(element(view, "button[phx-click='test_image_to_text']"))
    assert has_element?(view, "span", "✗ error")
    assert render(view) =~ "PING_FAILED"
  end

  test "installation diagnostic reports a missing converter", %{conn: conn} do
    CrawlerIngestFixture.override("/missing/crawler-ingest")
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")
    assert check_installation(view) =~ "crawler-ingest executable not found. Rebuild the release."
  end

  test "installation diagnostic reports the converter version", %{conn: conn} do
    CrawlerIngestFixture.install(%{"--version" => "echo 'crawler-ingest 0.1.0'"})
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")
    assert render(view) =~ "not tested"
    assert check_installation(view) =~ "crawler-ingest 0.1.0"
  end

  test "installation diagnostic reports a failed probe and escapes its output", %{conn: conn} do
    CrawlerIngestFixture.install(%{"--version" => "echo 'PDF probe <failed>' >&2; exit 17"})
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")
    assert render(view) =~ "not tested"

    html = check_installation(view)
    assert html =~ "crawler-ingest version check failed (17): PDF probe &lt;failed&gt;"
    refute html =~ "PDF probe <failed>"
  end

  test "installation diagnostic reports a non-executable converter without exposing its path", %{
    conn: conn
  } do
    executable = CrawlerIngestFixture.install(%{"--version" => "exit 0"})
    File.chmod!(executable, 0o644)
    {:ok, view, _html} = live(conn, ~p"/bo/ai-diagnostics")
    assert render(view) =~ "not tested"

    html = check_installation(view)
    assert html =~ "crawler-ingest executable not found"
    refute html =~ executable
    refute html =~ "stacktrace"
  end

  defp check_installation(view) do
    render_click(element(view, "button[phx-click='test_pdf_pipeline']"))
    render_async(view, 5_000)
  end
end
