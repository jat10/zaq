# lib/zaq_web/components/chat_message.ex
defmodule ZaqWeb.Components.ChatMessage do
  @moduledoc """
  Shared chat bubble components used by ChatLive and ConversationDetailLive.

  Both views render the same user/assistant message design:
  - User: right-aligned bubble on elevated surface (`.zaq-chat-user-bubble`)
  - Assistant: left-aligned column with ZAQ avatar, flat body on transcript surface,
    optional danger feedback for structured errors, source rows, confidence bar

  Channel history opts into reversed alignment with `align`. Person names enable
  initials avatars; assistants retain the ZAQ icon alongside an optional name.
  Bubble footers follow the selected side; interactive chat defaults remain as above.
  Tool activity precedes the answer. Recorded durations are inline; running steps
  use a viewer-local elapsed estimate, never a fabricated persisted measurement.
  Tool-bearing bubbles reserve their available width even before answer text arrives.
  Status colors use semantic success/danger/neutral tokens; only running status
  gently pulses, respecting the viewer's reduced-motion preference.
  Optional delivery states distinguish transport evidence from generation errors:
  the answer stays visible, with semantic tone and a safe details control. Defaults
  retain the sent-message design for other consumers.

  Usage:

      <ChatMessage.user_bubble content={msg.body} timestamp={msg.timestamp}>
        <:actions>..copy button..</:actions>
      </ChatMessage.user_bubble>

      <ChatMessage.assistant_bubble
        content={msg.body}
        timestamp={msg.timestamp}
        confidence={msg.confidence}
        sources={msg.sources}
      >
        <:actions>..rating or feedback buttons..</:actions>
      </ChatMessage.assistant_bubble>

      <ChatMessage.rating_feedback_note comment={saved_comment} />
  """
  use Phoenix.Component
  use ZaqWeb, :verified_routes

  import ZaqWeb.Helpers.DateFormat, only: [format_time: 1]
  import ZaqWeb.CoreComponents, only: [icon: 1]
  alias Phoenix.LiveView.JS
  alias ZaqWeb.Components.AgentTracePanel
  alias ZaqWeb.Components.BOModal
  alias ZaqWeb.Components.DesignSystem.Button, as: DSButton
  alias ZaqWeb.Components.DesignSystem.IngestionFileGridView
  alias ZaqWeb.Components.DesignSystem.IngestionFileIcon
  alias ZaqWeb.Components.DesignSystem.Table.Grid
  alias ZaqWeb.Components.Drawer
  alias ZaqWeb.Helpers.Markdown
  alias ZaqWeb.Helpers.SizeFormat

  alias ZaqWeb.Live.BO.PreviewHelpers

  # ---------------------------------------------------------------------------
  # User bubble (right-aligned, elevated surface)
  # ---------------------------------------------------------------------------

  attr :content, :string, required: true
  attr :timestamp, :any, required: true
  attr :filters, :list, default: []
  attr :attachments, :list, default: []
  attr :attachment_group_id, :string, default: nil
  attr :align, :atom, values: [:left, :right], default: :right
  attr :author_name, :string, default: nil
  attr :person_id, :integer, default: nil

  slot :actions

  def user_bubble(assigns) do
    assigns = assign(assigns, :body_html, build_body_html(assigns.content, assigns.filters))

    ~H"""
    <div
      class={[
        "flex gap-2",
        if(@align == :left,
          do: "justify-start animate-slide-in-left",
          else: "justify-end animate-slide-in-right"
        )
      ]}
      data-testid="chat-user-bubble"
      data-align={@align}
    >
      <ZaqWeb.Components.PersonAvatar.avatar
        :if={@author_name}
        name={@author_name}
        person_id={@person_id}
      />
      <div class={["max-w-[70%]", @attachments != [] && "w-full"]}>
        <p :if={@author_name} class="zaq-text-caption mb-1">{@author_name}</p>
        <div class="zaq-chat-user-bubble">
          <%!-- Use div (not p): body_html may include buttons from @-filters; p+interactive HTML breaks layout in browsers. --%>
          <div class="zaq-text-body whitespace-pre-wrap">{@body_html}</div>
          <.attachment_list attachments={@attachments} group_id={@attachment_group_id} />
        </div>
        <div class={[
          "flex items-center gap-2 mt-1",
          if(@align == :left, do: "justify-start pl-1", else: "justify-end pr-1")
        ]}>
          <span class="zaq-text-caption" style="color: var(--zaq-text-color-body-tertiary);">
            {format_time(@timestamp)}
          </span>
          {render_slot(@actions)}
        </div>
      </div>
    </div>
    """
  end

  attr :attachments, :list, required: true
  attr :preview_event, :string, default: nil

  attr :group_id, :string, default: nil

  defp attachment_list(assigns) do
    id =
      "chat-files-" <>
        Base.url_encode64(
          :crypto.hash(:sha256, :erlang.term_to_binary({assigns.group_id, assigns.attachments})),
          padding: false
        )

    trigger = "#{id}-trigger"

    open =
      JS.remove_attribute("hidden", to: "##{id}")
      |> JS.set_attribute({"aria-expanded", "true"}, to: "##{trigger}")
      |> JS.dispatch("zaq:dialog-open", to: "##{id}")

    close =
      JS.set_attribute({"hidden", ""}, to: "##{id}")
      |> JS.set_attribute({"aria-expanded", "false"}, to: "##{trigger}")
      |> JS.dispatch("zaq:dialog-close", to: "##{id}")

    assigns = assign(assigns, id: id, trigger: trigger, open: open, close: close)

    ~H"""
    <div class="zaq-chat-attachment-row">
      <.attachment_cards
        attachments={Enum.take(@attachments, 3)}
        preview_event={@preview_event}
        drawer?={false}
        close_drawer={nil}
      />
      <DSButton.button
        :if={length(@attachments) > 3}
        id={@trigger}
        variant={:secondary}
        class="zaq-chat-attachment-more"
        aria-haspopup="dialog"
        aria-expanded="false"
        aria-controls={@id}
        phx-click={@open}
        aria-label={"More files (#{length(@attachments) - 3})"}
        title={"More files (#{length(@attachments) - 3})"}
      >
        +{length(@attachments) - 3}
      </DSButton.button>
    </div>
    <%= if length(@attachments) > 3 do %>
      <Drawer.drawer
        id={@id}
        is_open={false}
        client_controlled={true}
        on_close={@close}
        return_focus_id={@trigger}
        panel_class="zaq-chat-attachment-drawer"
      >
        <:header>
          <h3 id={"#{@id}-title"} class="zaq-text-h3">Attached files ({length(@attachments)})</h3>
        </:header>
        <.attachment_cards
          attachments={@attachments}
          preview_event={@preview_event}
          drawer?={true}
          close_drawer={@close}
        />
      </Drawer.drawer>
    <% end %>
    """
  end

  attr :attachments, :list, required: true
  attr :preview_event, :string, default: nil
  attr :drawer?, :boolean, default: false
  attr :close_drawer, :any, default: nil

  defp attachment_cards(assigns) do
    ~H"""
    <div
      :if={@attachments != []}
      class={["zaq-chat-attachments mt-3", @drawer? && "zaq-chat-attachments--drawer"]}
      data-count={length(@attachments)}
      tabindex="0"
      role="region"
      aria-label="Attached files"
    >
      <Grid.grid_card
        :for={attachment <- @attachments}
        class="zaq-chat-attachment"
        data-testid="chat-attachment"
      >
        <:actions :if={attachment_value(attachment, "download_url")}>
          <DSButton.button
            href={attachment_value(attachment, "download_url")}
            download
            target="_blank"
            rel="noopener"
            variant={:secondary}
            icon="hero-arrow-down-tray"
            icon_only
            class="zaq-chat-attachment__download"
            aria-label={"Download #{attachment_value(attachment, "name") || "attachment"}"}
            title="Download file"
          />
        </:actions>
        <button
          :if={@preview_event && attachment_value(attachment, "preview_message_id")}
          type="button"
          class="zaq-chat-attachment__preview"
          phx-click={
            if(@close_drawer, do: JS.push(@close_drawer, @preview_event), else: @preview_event)
          }
          phx-value-message_id={attachment_value(attachment, "preview_message_id")}
          phx-value-attachment_index={attachment_value(attachment, "preview_attachment_index")}
          aria-label={"Preview #{attachment_value(attachment, "name") || "attachment"}"}
        >
          <.attachment_info attachment={attachment} />
        </button>
        <div
          :if={!(@preview_event && attachment_value(attachment, "preview_message_id"))}
          class="zaq-chat-attachment__preview"
        >
          <.attachment_info attachment={attachment} />
        </div>
      </Grid.grid_card>
    </div>
    """
  end

  defp attachment_details(attachment) do
    mime_type = attachment_value(attachment, "mime_type")
    size = attachment_value(attachment, "size")

    type =
      IngestionFileIcon.file_type_label(
        attachment_value(attachment, "name") || "Attachment",
        mime_type
      )

    [type, if(is_integer(size), do: SizeFormat.format_size(size))]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  attr :attachment, :map, required: true

  defp attachment_info(assigns) do
    ~H"""
    <IngestionFileGridView.file_summary
      name={attachment_value(@attachment, "name") || "Attachment"}
      mime_type={attachment_value(@attachment, "mime_type")}
      size={attachment_value(@attachment, "size")}
      layout={:inline}
      secondary_text={attachment_details(@attachment)}
      icon_class="zaq-chat-attachment__file-icon"
    />
    <span :if={attachment_value(@attachment, "downloadable") == false} class="zaq-text-caption">
      File unavailable
    </span>
    """
  end

  defp attachment_value(attachment, "download_url") when is_map(attachment),
    do: Map.get(attachment, "download_url") || Map.get(attachment, :download_url)

  defp attachment_value(attachment, "downloadable") when is_map(attachment),
    do: Map.get(attachment, "downloadable", Map.get(attachment, :downloadable))

  defp attachment_value(attachment, "preview_message_id") when is_map(attachment),
    do: Map.get(attachment, "preview_message_id", Map.get(attachment, :preview_message_id))

  defp attachment_value(attachment, "preview_attachment_index") when is_map(attachment),
    do:
      Map.get(
        attachment,
        "preview_attachment_index",
        Map.get(attachment, :preview_attachment_index)
      )

  defp attachment_value(attachment, key) when is_map(attachment) do
    Map.get(attachment, key) || Map.get(attachment, String.to_existing_atom(key))
  end

  # ---------------------------------------------------------------------------
  # Assistant bubble (left-aligned, white with ZAQ avatar)
  # ---------------------------------------------------------------------------

  attr :content, :string, required: true
  attr :timestamp, :any, required: true
  # When set, the body div receives a stable id for live message updates.
  attr :msg_id, :string, default: nil
  attr :confidence, :float, default: nil
  # List of sources — strings (file paths) or maps with "path" and optional "index"
  attr :sources, :list, default: []
  attr :attachments, :list, default: []
  attr :attachment_group_id, :string, default: nil
  attr :is_error, :boolean, default: false

  attr :delivery_state, :atom,
    values: [nil, :failed, :unconfirmed, :history_updating, :partial],
    default: nil

  attr :error_type, :atom, default: nil
  attr :attachment_preview_event, :string, default: nil
  attr :source_click_event, :string, default: nil
  attr :source_click_target, :string, default: nil
  attr :source_preview_path, :any, default: nil
  attr :saved_feedback_reasons, :string, default: nil
  attr :saved_feedback_user_comment, :string, default: nil

  attr :tool_steps, :list,
    default: [],
    doc: "Validated public tool activity, ordered by sequence."

  attr :tool_steps_id, :string,
    default: nil,
    doc: "Stable message-scoped prefix for live timer hook IDs."

  attr :align, :atom, values: [:left, :right], default: :left
  attr :author_name, :string, default: nil
  attr :person_id, :integer, default: nil

  slot :actions

  def assistant_bubble(assigns) do
    assigns =
      assigns
      |> assign(
        :pending_delivery?,
        assigns.delivery_state in [:failed, :unconfirmed, :history_updating]
      )
      |> assign(:rendered_content, assigns.content |> Markdown.render() |> Phoenix.HTML.raw())
      |> assign_error_parts()
      |> assign(
        :show_saved_feedback?,
        feedback_note_visible?(%{
          reasons: assigns.saved_feedback_reasons,
          user_comment: assigns.saved_feedback_user_comment
        })
      )

    ~H"""
    <div
      class={[
        "min-w-0",
        (@tool_steps != [] or @attachments != []) && "w-full",
        if(@align == :right, do: "animate-slide-in-right", else: "animate-slide-in-left")
      ]}
      data-testid="chat-assistant-bubble"
      data-align={@align}
      data-delivery-state={@delivery_state}
    >
      <div class={["flex min-w-0", if(@align == :right, do: "justify-end", else: "justify-start")]}>
        <div class={[
          "flex min-w-0 gap-4",
          if(@attachments != [], do: "max-w-full", else: "max-w-[82%]"),
          @pending_delivery? && "zaq-chat-delivery-column",
          (@tool_steps != [] or @attachments != []) && "w-full",
          @align == :right && "flex-row-reverse"
        ]}>
          <div class="shrink-0 mt-0.5">
            <img
              src={~p"/images/zaq.png"}
              alt="ZAQ"
              class="w-8 h-8 rounded-lg object-contain"
            />
          </div>

          <div
            class={["flex-1 min-w-0", @pending_delivery? && "zaq-chat-delivery"]}
            data-delivery-tone={@delivery_state}
          >
            <p :if={@author_name} class="zaq-text-caption mb-1">{@author_name}</p>
            <ol :if={@tool_steps != []} aria-label="Tool activity" class="zaq-layout-stack-tight mb-2">
              <li
                :for={step <- @tool_steps}
                id={@tool_steps_id && "#{@tool_steps_id}-tool-#{step["sequence"]}"}
                phx-hook={@tool_steps_id && "ToolStepTimer"}
                class="zaq-text-caption"
                data-tool-step-id={step["id"]}
                data-tool-state={step["state"]}
              >
                <span class="break-words">{step["label"]}</span>
                <span aria-hidden="true"> · </span>
                <span
                  class={step["state"] == "running" && "motion-safe:animate-pulse"}
                  style={"color: var(#{tool_status_color(step["state"])}); animation-duration: 3s; animation-timing-function: ease-in-out;"}
                >{step["state"]}</span><span :if={
                  step["state"] == "running" or is_integer(step["duration_ms"])
                }> · <span
                  data-tool-duration
                  title={
                    step["state"] == "running" &&
                      "Approximate elapsed time since first observed on this page"
                  }
                >{tool_duration(step)}</span></span>
              </li>
            </ol>
            <%= if @is_error && (@error_detail || @error_type != nil) do %>
              <%= if @error_type == :budget_exceeded do %>
                <p
                  class="zaq-text-body-sm leading-relaxed mb-2"
                  style="color: var(--zaq-text-color-body-danger);"
                >
                  {@error_summary}
                </p>
                <div class="mt-1 mb-2">
                  <p class="zaq-text-body-sm mb-3" style="color: var(--zaq-text-color-body-success);">
                    Top up your wallet to continue using ZAQ Router.
                  </p>
                  <a
                    href={@portal_url}
                    target="_blank"
                    rel="noopener noreferrer"
                    class="zaq-btn zaq-btn-primary zaq-btn-text_label-default inline-flex items-center gap-1.5"
                  >
                    Top up wallet
                    <svg
                      width="12"
                      height="12"
                      viewBox="0 0 24 24"
                      fill="none"
                      stroke="currentColor"
                      stroke-width="2"
                      stroke-linecap="round"
                      stroke-linejoin="round"
                    >
                      <path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6" />
                      <polyline points="15 3 21 3 21 9" />
                      <line x1="10" y1="14" x2="21" y2="3" />
                    </svg>
                  </a>
                </div>
              <% else %>
                <div
                  class="zaq-feedback-banner zaq-danger zaq-text-body-sm"
                  style="flex-direction: column; align-items: stretch;"
                >
                  <p class="leading-relaxed mb-2" style="color: inherit;">{@error_summary}</p>
                  <div class="relative">
                    <pre
                      class="zaq-text-code leading-relaxed overflow-x-auto whitespace-pre-wrap break-all"
                      style="color: inherit;"
                    >{@error_detail}</pre>
                    <button
                      type="button"
                      phx-click="copy_message"
                      phx-value-text={@error_detail}
                      class="zaq-chat-message__icon-btn absolute top-1.5 right-1.5"
                      style="color: inherit;"
                      title="Copy error detail"
                    >
                      <svg
                        width="11"
                        height="11"
                        viewBox="0 0 24 24"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2"
                        stroke-linecap="round"
                        stroke-linejoin="round"
                      >
                        <rect x="9" y="9" width="13" height="13" rx="2"></rect>
                        <path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"></path>
                      </svg>
                    </button>
                  </div>
                </div>
              <% end %>
            <% else %>
              <%!-- Body — markdown is rendered before display and patched immediately. --%>
              <div
                id={@msg_id && "msg-body-#{@msg_id}"}
                class="zaq-text-body leading-relaxed [&>p]:mb-2 [&>p:last-child]:mb-0 [&>ul]:list-disc [&>ul]:pl-4 [&>ol]:list-decimal [&>ol]:pl-4"
                style={
                  if(@is_error,
                    do: "color: var(--zaq-text-color-body-danger);",
                    else: "color: var(--zaq-text-color-body-default);"
                  )
                }
              >
                {@rendered_content}
              </div>
            <% end %>

            <.attachment_list
              attachments={@attachments}
              preview_event={@attachment_preview_event}
              group_id={@attachment_group_id || @msg_id}
            />

            <%!-- Source references (flat rows) --%>
            <div
              :if={@sources != []}
              class="grid grid-cols-2 gap-1.5 mt-3 pt-2.5"
              style="border-top: var(--zaq-border-thickness-default) solid var(--zaq-border-color-default);"
            >
              <.source_card
                :for={source <- @sources}
                source={source}
                click_event={@source_click_event}
                click_target={@source_click_target}
                preview_path_builder={@source_preview_path}
              />
            </div>

            <%!-- Meta row: timestamp + confidence bar + actions --%>
            <div class={[
              "flex items-center gap-2 mt-1.5",
              @delivery_state && "flex-wrap",
              if(@align == :right, do: "justify-end mr-0.5", else: "justify-start ml-0.5")
            ]}>
              <span class="zaq-text-caption" style="color: var(--zaq-text-color-body-tertiary);">
                <span :if={@pending_delivery?}>Generated </span>
                {format_time(@timestamp)}
              </span>

              <%!-- Confidence bar --%>
              <div
                :if={@confidence && @confidence > 0}
                class="flex items-center gap-1.5"
                title={"#{trunc(Float.round(@confidence * 100, 0))}% confidence"}
              >
                <div
                  class="w-16 h-1.5 rounded-full overflow-hidden box-border"
                  style="background-color: var(--zaq-surface-color-raised); border: var(--zaq-border-thickness-default) solid var(--zaq-border-color-default);"
                >
                  <div class="h-full rounded-full" style={confidence_bar_fill_style(@confidence)} />
                </div>
                <span class="zaq-text-caption" style="color: var(--zaq-text-color-body-tertiary);">
                  {trunc(Float.round(@confidence * 100, 0))}%
                </span>
              </div>

              <%!-- Actions slot (copy/feedback in chat, ratings in conversation detail) --%>
              <div class={["flex items-center gap-0.5", @delivery_state && "flex-wrap"]}>
                <.delivery_status
                  :if={@delivery_state && @msg_id}
                  state={@delivery_state}
                  message_id={@msg_id}
                />
                {render_slot(@actions)}
              </div>
            </div>

            <.rating_feedback_note
              :if={@show_saved_feedback?}
              reasons={@saved_feedback_reasons}
              user_comment={@saved_feedback_user_comment}
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr :state, :atom, required: true
  attr :message_id, :string, required: true

  def delivery_status(assigns) do
    ~H"""
    <button
      type="button"
      class="zaq-chat-delivery-status zaq-text-caption"
      data-testid="delivery-status"
      data-delivery-tone={@state}
      aria-label={"#{delivery_label(@state)} — show details"}
      phx-click={JS.push_focus() |> JS.push("open_delivery_info")}
      phx-value-id={@message_id}
    >
      <.icon name={delivery_icon(@state)} class="zaq-icon-sm" />
      {delivery_label(@state)}
    </button>
    """
  end

  attr :message, :map, required: true

  def delivery_details(assigns) do
    parts = Map.get(assigns.message.delivery, :parts, [])

    assigns =
      assign(
        assigns,
        :failed_parts,
        Enum.filter(parts, &(&1["outcome"] in ["failed", "unconfirmed", "unattempted"]))
      )

    ~H"""
    <BOModal.modal_shell
      id="channel-delivery-details"
      title={delivery_label(@message.delivery.state)}
      cancel_event="close_delivery_info"
      role="dialog"
      aria-modal="true"
      aria-label={delivery_label(@message.delivery.state)}
      phx-remove={JS.pop_focus()}
    >
      <.focus_wrap
        id="channel-delivery-details-focus"
        phx-mounted={JS.focus_first(to: "#channel-delivery-details-focus")}
        class="zaq-layout-stack"
        style="color: var(--zaq-text-color-body-default);"
      >
        <p class="zaq-text-body">{@message.delivery.reason}</p>
        <ol
          :if={@failed_parts != []}
          class="zaq-layout-stack"
          aria-label="Unsuccessful delivery parts"
        >
          <li
            :for={part <- @failed_parts}
            class="zaq-layout-stack-tight"
            data-testid="delivery-failed-part"
          >
            <p class="zaq-text-h4">{delivery_part_title(part)}</p>
            <p class="zaq-text-body-sm">
              <strong>{delivery_part_outcome(part)}</strong> — {delivery_part_reason(part)}
            </p>
            <p :if={part["attachment_refs"] != []} class="zaq-text-caption">
              Files {delivery_part_files(part)}
            </p>
            <p :if={part["provider_code"]} class="zaq-text-caption">
              Provider code {part["provider_code"]}
            </p>
            <p :if={part["omitted_attachment_count"] > 0} class="zaq-text-caption">
              {part["omitted_attachment_count"]} additional files omitted.
            </p>
          </li>
        </ol>
        <p :if={Map.get(@message.delivery, :omitted_part_count, 0) > 0} class="zaq-text-caption">
          {@message.delivery.omitted_part_count} additional unsuccessful parts omitted.
        </p>
        <p :if={@message.delivery[:provider_code]} class="zaq-text-caption">
          Provider code {@message.delivery.provider_code}
        </p>
        <p class="zaq-text-caption">Generated {format_time(@message.inserted_at)}</p>
        <p :if={@message.delivery[:observed_at]} class="zaq-text-caption">
          Outcome recorded {@message.delivery.observed_at}
        </p>
        <DSButton.button
          variant={:secondary}
          phx-click="close_delivery_info"
          style="color: var(--zaq-text-color-body-default);"
        >
          Close
        </DSButton.button>
      </.focus_wrap>
    </BOModal.modal_shell>
    """
  end

  @doc "Names delivery presentation states without implying automatic resend."
  def delivery_label(:failed), do: "Delivery failed"
  def delivery_label(:partial), do: "Partially delivered"
  def delivery_label(:unconfirmed), do: "Delivery unconfirmed"
  def delivery_label(:history_updating), do: "Delivered — history updating"
  def delivery_label(:delivered), do: "Delivery confirmed"

  defp delivery_icon(:failed), do: "hero-exclamation-circle"
  defp delivery_icon(:partial), do: "hero-exclamation-circle"
  defp delivery_icon(:history_updating), do: "hero-check-circle"
  defp delivery_icon(_state), do: "hero-question-mark-circle"

  defp delivery_part_title(part) do
    label =
      case part["operation"] do
        "upload" -> "File upload"
        "prepare" -> "File preparation"
        "configure" -> "File configuration"
        "edit" -> "Message update"
        _ -> "Message"
      end

    case part["group_id"] do
      group when is_integer(group) -> "#{label} #{group + 1}"
      _ -> label
    end
  end

  defp delivery_part_outcome(%{"outcome" => "unconfirmed"}), do: "Unconfirmed"
  defp delivery_part_outcome(%{"outcome" => "unattempted"}), do: "Not attempted"
  defp delivery_part_outcome(%{"reason" => "rejected"}), do: "Rejected"
  defp delivery_part_outcome(_), do: "Failed"

  defp delivery_part_reason(%{"outcome" => "unconfirmed", "reason" => "timeout"}),
    do: "This part timed out. The provider may have accepted this part."

  defp delivery_part_reason(%{"outcome" => "unconfirmed"}),
    do: "No definitive outcome is recorded. The provider may have accepted this part."

  defp delivery_part_reason(%{"outcome" => "unattempted"}),
    do: "This part was not attempted after an earlier failure."

  defp delivery_part_reason(%{"reason" => "rejected"}), do: "The provider rejected this part."

  defp delivery_part_reason(%{"reason" => "size_limit"}),
    do: "This part exceeds the connector's size limit."

  defp delivery_part_reason(%{"stage" => "configuration"}),
    do: "The connector's file settings were unavailable."

  defp delivery_part_reason(_), do: "This part could not be delivered."

  defp delivery_part_files(part), do: Enum.map_join(part["attachment_refs"], ", ", &(&1 + 1))

  defp tool_status_color("succeeded"), do: "--zaq-text-color-body-success"
  defp tool_status_color("failed"), do: "--zaq-text-color-body-danger"
  defp tool_status_color(_state), do: "--zaq-text-color-body-tertiary"

  defp tool_duration(%{"state" => "running"}), do: "~0 s"
  defp tool_duration(%{"duration_ms" => ms}) when ms < 1000, do: "#{ms} ms"
  defp tool_duration(%{"duration_ms" => ms}), do: "#{Float.round(ms / 1000, 1)} s"

  attr :available, :boolean, default: false
  attr :message_id, :string, required: true
  attr :open_event, :string, required: true

  def message_info_button(assigns) do
    ~H"""
    <button
      :if={@available}
      type="button"
      phx-click={@open_event}
      phx-value-id={@message_id}
      class="zaq-chat-message__icon-btn"
      style="color: var(--zaq-icon-color-default);"
      title="Show message information"
      data-testid={"message-info-#{@message_id}"}
    >
      <svg
        width="13"
        height="13"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <circle cx="12" cy="12" r="10"></circle>
        <line x1="12" y1="8" x2="12" y2="12"></line>
        <line x1="12" y1="16" x2="12.01" y2="16"></line>
      </svg>
    </button>
    """
  end

  attr :text, :string, required: true
  attr :class, :string, default: ""

  def copy_action_button(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="copy_message"
      phx-value-text={@text}
      class={"zaq-chat-message__icon-btn #{String.trim(@class)}"}
      style="color: var(--zaq-icon-color-default);"
      title="Copy"
    >
      <svg
        width="13"
        height="13"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <rect x="9" y="9" width="13" height="13" rx="2"></rect>
        <path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"></path>
      </svg>
    </button>
    """
  end

  @doc """
  Read-only note shown under an assistant bubble when a negative rating includes saved feedback.

  Used on conversation history detail; not shown in the live chat transcript.
  """
  attr :reasons, :string, default: nil
  attr :user_comment, :string, default: nil

  def rating_feedback_note(assigns) do
    assigns = assign(assigns, :visible?, feedback_note_visible?(assigns))

    ~H"""
    <div
      :if={@visible?}
      class="zaq-feedback-banner zaq-warning zaq-chat-rating-feedback-note"
      data-testid="rating-feedback-note"
    >
      <p :if={@reasons} class="zaq-text-body-sm">
        <span class="font-semibold">Reasons:</span> {@reasons}
      </p>
      <p :if={@user_comment} class="zaq-text-body-sm">
        <span class="font-semibold">Feedback:</span> {@user_comment}
      </p>
    </div>
    """
  end

  attr :message_id, :string, required: true
  attr :feedback, :atom, default: nil
  attr :count, :integer, default: nil
  attr :read_only, :boolean, default: false

  def feedback_positive_button(assigns) do
    ~H"""
    <.dynamic_tag
      tag_name={if @read_only, do: "span", else: "button"}
      {if @read_only, do: %{}, else: %{type: "button"}}
      phx-click={if !@read_only, do: "feedback"}
      phx-value-id={if !@read_only, do: @message_id}
      phx-value-type={if !@read_only, do: "positive"}
      data-reaction-type="positive"
      data-read-only={to_string(@read_only)}
      role={if @read_only, do: "img"}
      aria-label={if is_nil(@count), do: "Good response", else: "Positive reactions: #{@count}"}
      aria-pressed={if !@read_only, do: to_string(@feedback == :positive)}
      data-feedback-active={to_string(@feedback == :positive)}
      class="zaq-chat-message__icon-btn"
      style={
        if @feedback == :positive,
          do:
            "background-color: var(--zaq-surface-color-success); color: var(--zaq-text-color-body-success);",
          else: "color: var(--zaq-icon-color-default);"
      }
      title="Good response"
    >
      <svg
        aria-hidden="true"
        width="13"
        height="13"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <path d="M14 9V5a3 3 0 0 0-3-3l-4 9v11h11.28a2 2 0 0 0 2-1.7l1.38-9a2 2 0 0 0-2-2.3zM7 22H4a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2h3">
        </path>
      </svg>
      <span
        :if={is_integer(@count) and @count > 0}
        class="zaq-chat-message__reaction-count zaq-text-caption"
      >{@count}</span>
    </.dynamic_tag>
    """
  end

  attr :message_id, :string, required: true
  attr :feedback, :atom, default: nil
  attr :count, :integer, default: nil
  attr :read_only, :boolean, default: false

  def feedback_negative_button(assigns) do
    ~H"""
    <.dynamic_tag
      tag_name={if @read_only, do: "span", else: "button"}
      {if @read_only, do: %{}, else: %{type: "button"}}
      phx-click={if !@read_only, do: "feedback"}
      phx-value-id={if !@read_only, do: @message_id}
      phx-value-type={if !@read_only, do: "negative"}
      data-reaction-type="negative"
      data-read-only={to_string(@read_only)}
      role={if @read_only, do: "img"}
      aria-label={if is_nil(@count), do: "Poor response", else: "Negative reactions: #{@count}"}
      aria-pressed={if !@read_only, do: to_string(@feedback == :negative)}
      data-feedback-active={to_string(@feedback == :negative)}
      class="zaq-chat-message__icon-btn"
      style={
        if @feedback == :negative,
          do:
            "background-color: var(--zaq-surface-color-danger); color: var(--zaq-text-color-body-danger);",
          else: "color: var(--zaq-icon-color-default);"
      }
      title="Poor response"
    >
      <svg
        aria-hidden="true"
        width="13"
        height="13"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <path d="M10 15v4a3 3 0 0 0 3 3l4-9V2H5.72a2 2 0 0 0-2 1.7l-1.38 9a2 2 0 0 0 2 2.3zm7-13h2.67A2.31 2.31 0 0 1 22 4v7a2.31 2.31 0 0 1-2.33 2H17">
        </path>
      </svg>
      <span
        :if={is_integer(@count) and @count > 0}
        class="zaq-chat-message__reaction-count zaq-text-caption"
      >{@count}</span>
    </.dynamic_tag>
    """
  end

  attr :visible, :boolean, default: false
  attr :message_id, :string, default: nil
  attr :message_info, :map, default: %{}
  attr :expanded_ids, :any, default: nil
  attr :close_event, :string, required: true
  attr :toggle_event, :string, required: true
  attr :artifact_url, :any, default: nil

  def message_info_popin(assigns) do
    assigns = assign_new(assigns, :expanded_ids, fn -> MapSet.new() end)

    ~H"""
    <div
      :if={@visible and is_binary(@message_id)}
      class="fixed inset-0 bg-black/40 backdrop-blur-sm flex items-center justify-center z-50"
      data-testid="message-info-popin"
    >
      <div class="bg-white rounded-2xl shadow-2xl p-5 w-[min(800px,95vw)] max-h-[85vh] border border-black/10 overflow-hidden">
        <div class="flex items-center justify-between mb-3">
          <p class="font-mono text-sm font-bold text-[#2c3a50]">
            Message information
          </p>
          <button
            type="button"
            phx-click={@close_event}
            class="font-mono text-[0.72rem] px-2 py-1 rounded-md border border-black/10 text-black/60 hover:bg-black/5"
          >
            Close
          </button>
        </div>

        <div class="overflow-y-auto pr-1" style="max-height: calc(85vh - 90px);">
          <AgentTracePanel.agent_trace_panel
            message_info={@message_info}
            expanded_ids={@expanded_ids}
            toggle_event={@toggle_event}
            artifact_url={@artifact_url}
          />
        </div>
      </div>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Source card component
  # ---------------------------------------------------------------------------

  attr :source, :any, required: true
  attr :click_event, :string, default: nil
  attr :click_target, :string, default: nil
  attr :preview_path_builder, :any, default: nil

  defp source_card(assigns) do
    assigns =
      assigns
      |> assign(
        :preview_path,
        if(assigns.preview_path_builder,
          do: assigns.preview_path_builder.(assigns.source),
          else: source_preview_path_for_modal(assigns.source)
        )
      )
      |> assign(:click_target_attrs, click_target_attrs(assigns.click_target))

    ~H"""
    <button
      :if={@click_event && @preview_path}
      type="button"
      phx-click={@click_event}
      phx-value-path={@preview_path}
      {@click_target_attrs}
      data-testid="source-chip"
      class="zaq-chat-source-row"
    >
      <svg
        class="w-3 h-3 flex-shrink-0"
        style="color: var(--zaq-text-color-body-accent);"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        viewBox="0 0 24 24"
      >
        <path
          stroke-linecap="round"
          stroke-linejoin="round"
          d="M9 12h6m-6 4h6m2 5H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z"
        />
      </svg>
      <span class="zaq-text-code truncate">{source_label(@source)}</span>
    </button>

    <button
      :if={@click_event && is_nil(@preview_path)}
      type="button"
      data-testid="source-chip"
      class="zaq-chat-source-row"
      title="Preview unavailable"
      disabled
    >
      <svg
        class="w-3 h-3 flex-shrink-0"
        style="color: var(--zaq-text-color-body-tertiary);"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        viewBox="0 0 24 24"
      >
        <path
          stroke-linecap="round"
          stroke-linejoin="round"
          d="M9 12h6m-6 4h6m2 5H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z"
        />
      </svg>
      <span class="zaq-text-code truncate">{source_label(@source)}</span>
    </button>

    <.link
      :if={is_nil(@click_event) && source_preview_path(@source) != "#"}
      navigate={source_preview_path(@source)}
      data-testid="source-chip"
      class="zaq-chat-source-row"
    >
      <svg
        class="w-3 h-3 flex-shrink-0"
        style="color: var(--zaq-text-color-body-accent);"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        viewBox="0 0 24 24"
      >
        <path
          stroke-linecap="round"
          stroke-linejoin="round"
          d="M9 12h6m-6 4h6m2 5H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z"
        />
      </svg>
      <span class="zaq-text-code truncate">{source_label(@source)}</span>
    </.link>

    <button
      :if={is_nil(@click_event) && source_preview_path(@source) == "#"}
      type="button"
      data-testid="source-chip"
      class="zaq-chat-source-row"
      disabled
    >
      <svg
        class="w-3 h-3 flex-shrink-0"
        style="color: var(--zaq-text-color-body-tertiary);"
        fill="none"
        stroke="currentColor"
        stroke-width="2"
        viewBox="0 0 24 24"
      >
        <path
          stroke-linecap="round"
          stroke-linejoin="round"
          d="M9 12h6m-6 4h6m2 5H7a2 2 0 01-2-2V5a2 2 0 012-2h5.586a1 1 0 01.707.293l5.414 5.414a1 1 0 01.293.707V19a2 2 0 01-2 2z"
        />
      </svg>
      <span class="zaq-text-code truncate">{source_label(@source)}</span>
    </button>
    """
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp source_label(%{"index" => index, "path" => path}) when is_integer(index),
    do: "[#{index}] #{Path.basename(path)}"

  defp source_label(%{"index" => index, "type" => "memory", "label" => label})
       when is_integer(index),
       do: "[#{index}] Internal memory - #{humanize_memory_label(label)}"

  defp source_label(%{index: index, path: path}) when is_integer(index),
    do: "[#{index}] #{Path.basename(path)}"

  defp source_label(%{index: index, type: "memory", label: label}) when is_integer(index),
    do: "[#{index}] Internal memory - #{humanize_memory_label(label)}"

  defp source_label(source) when is_binary(source), do: Path.basename(source)
  defp source_label(%{"path" => path}), do: Path.basename(path)
  defp source_label(%{"title" => title}), do: title
  defp source_label(_), do: "source"

  defp source_preview_path_for_modal(source) when is_binary(source) and source != "" do
    if PreviewHelpers.previewable_path?(source), do: source, else: nil
  end

  defp source_preview_path_for_modal(%{"path" => path}) when is_binary(path) do
    if PreviewHelpers.previewable_path?(path), do: path, else: nil
  end

  defp source_preview_path_for_modal(%{"type" => "memory"}), do: nil

  defp source_preview_path_for_modal(%{path: path}) when is_binary(path) do
    if PreviewHelpers.previewable_path?(path), do: path, else: nil
  end

  defp source_preview_path_for_modal(_), do: nil

  defp source_preview_path(source) when is_binary(source) and source != "",
    do: "/bo/preview/#{source}"

  defp source_preview_path(%{"path" => path}) when is_binary(path) and path != "",
    do: "/bo/preview/#{path}"

  defp source_preview_path(%{"type" => "memory"}), do: "#"

  defp source_preview_path(%{path: path}) when is_binary(path) and path != "",
    do: "/bo/preview/#{path}"

  defp source_preview_path(%{"id" => id}) when is_binary(id) and id != "",
    do: "/bo/files/#{id}"

  defp source_preview_path(_), do: "#"

  defp click_target_attrs(nil), do: %{}
  defp click_target_attrs(target), do: %{"phx-target" => target}

  defp confidence_bar_fill_style(c) do
    w = trunc(Float.round(c * 100, 0))

    fill =
      cond do
        c >= 0.8 -> "background:var(--zaq-gradient-neon);"
        c >= 0.5 -> "background-color:var(--zaq-surface-color-elevated);"
        true -> "background-color:var(--zaq-surface-color-danger-strong);"
      end

    "width:#{w}%;#{fill}"
  end

  defp humanize_memory_label(label) when is_binary(label) do
    label
    |> String.replace("_", " ")
    |> String.replace("-", " ")
  end

  defp humanize_memory_label(_), do: "LLM general knowledge"

  defp assign_error_parts(%{is_error: true, content: content} = assigns) do
    # Prefer structured error_type from metadata; fall back to body parsing for
    # messages loaded from DB that predate the structured field.
    error_type =
      case assigns[:error_type] do
        nil -> detect_error_type_from_body(content)
        type -> type
      end

    case String.split(content, "\n", parts: 2) do
      [summary, detail] when detail != "" ->
        assigns
        |> assign(:error_summary, summary)
        |> assign(:error_detail, detail)
        |> assign(:error_type, error_type)
        |> assign(
          :portal_url,
          if(error_type == :budget_exceeded, do: portal_base_url(), else: nil)
        )

      _ ->
        assigns
        |> assign(:error_summary, content)
        |> assign(:error_detail, nil)
        |> assign(:error_type, error_type)
        |> assign(
          :portal_url,
          if(error_type == :budget_exceeded, do: portal_base_url(), else: nil)
        )
    end
  end

  defp assign_error_parts(assigns),
    do:
      assigns
      |> assign(:error_summary, nil)
      |> assign(:error_detail, nil)
      |> assign(:error_type, nil)
      |> assign(:portal_url, nil)

  defp detect_error_type_from_body(content) do
    case String.split(content, "\n", parts: 2) do
      [_summary, detail] when detail != "" ->
        case Jason.decode(detail) do
          {:ok, %{"type" => "budget_exceeded"}} -> :budget_exceeded
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp portal_base_url, do: Application.get_env(:zaq, :user_portal_base_url, "#")

  defp build_body_html(content, []), do: Phoenix.HTML.html_escape(content)

  defp build_body_html(content, filters) do
    mention_map = Map.new(filters, fn f -> {"@#{f.label}", f} end)

    html =
      Regex.split(~r/(@\S+)/, content, include_captures: true)
      |> Enum.map_join("", fn part ->
        case Map.fetch(mention_map, part) do
          {:ok, %{type: :file, source_prefix: sp}} ->
            safe_label = part |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
            safe_path = sp |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

            ~s(<button type="button" phx-click="open_preview_modal" phx-value-path="#{safe_path}" class="underline cursor-pointer hover:opacity-80 transition-opacity">#{safe_label}</button>)

          {:ok, _folder_or_connector} ->
            safe_label = part |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
            ~s(<span class="underline opacity-80">#{safe_label}</span>)

          :error ->
            part |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
        end
      end)

    {:safe, html}
  end

  defp feedback_note_visible?(%{reasons: reasons, user_comment: user_comment}) do
    present_feedback_text?(reasons) or present_feedback_text?(user_comment)
  end

  defp present_feedback_text?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_feedback_text?(_), do: false
end
