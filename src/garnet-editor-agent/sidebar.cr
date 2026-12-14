require "./session"
require "./widgets"

module Garnet::Editor::Agent
  class Sidebar
    include Widgets
    getter entity : Entity

    private enum Page
      Chat
      Settings
      Confirm
    end

    private record Message, prompt : String, reply : String, attachment : String?

    # Separate instances let the user remove or promote one of two identical
    # prompts without affecting the other, even after a queue redraw.
    private class Draft
      getter text : String, attachment : Attachment?

      def initialize(@text, @attachment)
      end
    end

    @queue = [] of Draft
    @page = Page::Chat
    @mode = Mode::Plan
    @adapters = [] of Adapter
    @adapter : Adapter?
    @session : Session?
    @input : U::TextField
    @font : Garnet::Text::FontFamily
    @root : String
    @chat : Entity?
    @live : Entity?
    @composer : Entity?
    @menus = {} of String => Entity
    @pending_menu : Tuple(String, UInt64)?
    @settings : Editor::Settings
    @preferences = Preferences.new
    @shown_options : Options?
    @dispatching = false
    @focus_prompt = false
    @attachment : Attachment?
    @attachment_row : Entity?
    @sources = {} of String => Array(AttachmentSource)
    @rendered_mode : String?
    @last_plan : String?
    @notice : String?
    @history = Deque(Message).new
    @prompt : String?
    @sent : String?
    @seen = 0_u64
    @request = 0_u64
    @part = 0
    @working = false
    @last_status : String?
    @drawn = Time.instant

    def initialize(@workspace : Workspace, context : Context)
      @font = context.font
      @settings = context.settings
      @root = context.project_root || raise ArgumentError.new("Missing project directory")
      @input = U::TextField.new("", @font, 14_f32, max_bytes: 65536, multiline: true)
      @entity = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32,
        padding: 12_f32, gap: 8_f32, min_width: 0_f32, min_height: 0_f32), clip: true))
      @entity << Garnet::Name.new("agent:sidebar")
      @entity << U::BoxStyle.new(fill: :surface)
      begin
        @adapters = Adapter.discover(@root)
        preferred = @settings["garnet.agent", "adapter"].try(&.as_s?)
        @adapter = @adapters.find(&.key.==(preferred)) || @adapters.first?
        @preferences = preferences_for(@adapter)
      rescue ex
        @notice = ex.message
      end
      render
    end

    def toggle : Nil
      @pending_menu = nil
      @menus.each_value { |menu| menu << U::Shown.new(false) }
      @workspace.show_sidebar(!@workspace.sidebar_open?)
      @composer.try { |field| field << U::RequestFocus.new } if @workspace.sidebar_open?
    end

    def poll : Nil
      refresh_attachment_row if @rendered_mode != @workspace.mode
      session = @session || return
      session.poll
      sync_preferences(session)
      if @working && !session.busy? && session.can_continue? && !@queue.empty?
        dispatch { send_next }
        return
      end
      refresh_session(session)
      show_pending_menu(session) unless session.busy?
    end

    private def refresh_session(session : Session) : Nil
      request = session.permissions.request_id
      if request != @request || @last_status != session.status || @shown_options != session.options
        @workspace.show_sidebar(true) if request > 0
        @part = 0
        render
      elsif @working != session.busy? || @seen != session.revision
        if @working != session.busy? || !session.busy?
          render
        elsif request == 0 && Time.instant - @drawn > 80.milliseconds && @workspace.sidebar_open?
          @chat.try { |view| update_reply(view, session) }
        end
      end
    end

    def close : Nil
      @pending_menu = nil
      clear_menus
      @session.try &.close
      @session = nil
    end

    private def sources : Array(AttachmentSource)
      id = @workspace.mode
      @sources[id] ||= @workspace.plugins.mode(id).mode.attachment_sources
    end

    # Leave the draft, transcript position and pending approvals intact.
    private def refresh_attachment_row : Nil
      @rendered_mode = @workspace.mode
      buttons = @attachment_row || return
      render_attachment_buttons(buttons)
      return unless @notice
      @notice = nil
      @chat.try { |view| render_transcript(view) }
    end

    def can_attach?(kind : AttachmentKind) : Bool
      !!@adapter && @page.chat? && sources.any?(&.kind.==(kind))
    end

    def attach(kind : AttachmentKind) : Nil
      return unless can_attach?(kind)
      @workspace.show_sidebar(true)
      dispatch do
        set_attachment(sources.find!(&.kind.==(kind)).capture)
      end
    end

    private def set_attachment(snapshot : Attachment) : Nil
      @attachment = Session.checked_attachment(snapshot, Files.new(@root), @workspace.profile_session_path)
      @focus_prompt = true
    end

    private def dispatch(&) : Nil
      if @dispatching
        yield
        return
      end
      @dispatching = true
      @notice = nil
      begin
        yield
      rescue ex
        @notice = ex.message || "Agent action failed"
      ensure
        @dispatching = false
      end
      render
    end

    private def reset(mode : Mode = :plan, *, fresh = false) : Nil
      if !fresh && @mode.plan? && (last = @session.try(&.reply)) && !last.empty?
        @last_plan = last
      end
      close
      @mode = mode
      @page = Page::Chat
      @prompt = nil
      @sent = nil
      @history.clear
      @queue.clear
      if fresh
        @attachment = nil
        @last_plan = nil
        @input.buffer.replace_all("")
      end
    end

    private def start_session : Session
      adapter = @adapter || raise ArgumentError.new("Choose an installed ACP adapter in Settings.")
      @session.try { |session| @session = nil if session.closed? }
      @session ||= Session.new(@workspace, adapter, @mode, preferences: @preferences)
    end

    private def submit : Nil
      text = @input.buffer.text
      raise ArgumentError.new("Enter a message to send.") if text.blank?
      @pending_menu = nil
      draft = Draft.new(text, @attachment)
      if @working || !@queue.empty?
        @queue << draft
      else
        send_draft(draft)
      end
      @attachment = nil
      @input.buffer.replace_all("")
      @focus_prompt = true
    end

    private def send_draft(draft : Draft) : Nil
      if (previous = @prompt) && (session = @session)
        message = Message.new(previous, session.reply, @sent)
      end
      session = start_session
      session.submit(draft.text, draft.attachment)
      raise ArgumentError.new(session.error || "Could not start agent") if session.closed?
      if message
        @history.shift if @history.size >= 12
        @history << message
      end
      @prompt = draft.text
      @sent = draft.attachment.try(&.name)
    end

    private def send_next : Nil
      draft = @queue.first? || return
      send_draft(draft)
      @queue.shift
    end

    private def send_now(draft : Draft) : Nil
      return if @session.try(&.interrupting?)
      return unless @queue.includes?(draft)
      # Check a linked file before stopping useful work to send it.
      draft.attachment.try { |item| Session.checked_attachment(item, Files.new(@root), @workspace.profile_session_path) }
      @queue.delete(draft)
      @queue.unshift(draft)
      if (session = @session) && session.busy?
        session.interrupt
      else
        send_next
      end
    end

    private def render : Nil
      @rendered_mode = @workspace.mode
      clear_menus
      # Reuse the field across streaming, approval and turn boundaries. This
      # preserves its caret, text composition and focus while the user types.
      if @page.chat? && (field = @composer)
        @entity.delete(field)
      else
        @composer = nil
      end
      @entity.children.to_a.each &.kill!
      @chat = nil
      @live = nil
      @attachment_row = nil
      session = @session
      @request = session.try(&.permissions.request_id) || 0_u64
      @seen = session.try(&.revision) || 0_u64
      @working = !!session.try(&.busy?)
      @shown_options = session.try(&.options)
      @last_status = session.try(&.status)
      request = session.try(&.permissions.pending)
      render_title(request)
      if @page.confirm?
        render_confirmation
      elsif @page.settings?
        render_settings
      else
        if session && request
          render_review(session, request)
        else
          render_chat
        end
        render_composer if @adapter
      end
    end

    private def render_title(request : Action?) : Nil
      top = row
      if request
        top << label("Build · #{request.name}", :primary, 15_f32, grow: true)
      else
        top << label("Agent", size: 16_f32, grow: true)
      end
      if @working
        top << button("stop", "Stop", variant: :danger) { @session.try &.cancel }
      elsif @page.chat?
        top << button("new", "New chat", variant: :quiet) { reset(fresh: true) }
        top << button("settings", "Settings", variant: :quiet) { @page = Page::Settings }
      end
      @entity << top
    end

    private def render_confirmation : Nil
      view = stream
      view << label("Enable YOLO?", :destructive, 16_f32)
      view << paragraph("The agent can change files and run real commands without approval. Bash can read, modify or delete files outside this project. Use only with a trusted adapter and project.", id: "warning")
      view << paragraph("Switching modes starts a new conversation. New chats always open in Plan.", :muted)
      @entity << view
      actions = row
      actions << button("back", "Back", grow: true) { @page = Page::Chat }
      actions << button("enable-yolo", "Enable YOLO", variant: :danger, grow: true) { reset(:yolo) }
      @entity << actions
    end

    private def render_settings : Nil
      view = stream
      view << label("Local adapters", :primary, 14_f32)
      view << paragraph("Changing adapters starts a new chat. Only use adapters you trust. The provider can access project data and may send it to its service.", :muted)
      @adapters.each_with_index do |adapter, index|
        view << button("provider-#{index}", adapter.label[0, 30], current: adapter == @adapter) do
          select_adapter(adapter)
          @page = Page::Chat
        end
        view << paragraph(adapter.command, :muted, size: 12_f32)
      end
      view << paragraph("For another adapter, set GARNET_ACP_COMMAND to its absolute path and GARNET_ACP_ARGS to a JSON array. Restart Workshop after making changes.")
      if adapter = @adapter
        view << label("Permissions", :primary, 14_f32)
        view << paragraph("Forget session and saved approvals for #{adapter.label} in this project.", :muted)
        view << button("revoke", "Forget approvals") do
          grants = @session.try(&.permissions) || adapter.permissions(@root, @mode)
          grants.forget
          @notice = grants.warning || "Approvals cleared."
        end
      end
      @notice.try { |message| view << paragraph(message, :primary) }
      @entity << view
      @entity << button("back", "Back") { @page = Page::Chat }
    end

    # Dropdowns live on the workspace root, outside the clipped sidebar.
    private def clear_menus : Nil
      @menus.each_value(&.kill!)
      @menus.clear
    end

    private def select_mode(mode : Mode) : Nil
      return if mode == @mode || @working || !@queue.empty?
      dispatch do
        @focus_prompt = true
        mode.yolo? ? (@page = Page::Confirm) : reset(mode)
      end
    end

    private def render_chat : Nil
      if @mode.yolo?
        @entity << paragraph("YOLO · Real commands and writes run without approval.", :destructive, id: "warning")
      end
      @chat = view = stream
      @entity << view
      render_transcript(view)
    end

    private def render_composer : Nil
      render_queue unless @queue.empty?
      if item = @attachment
        attachment = row
        attachment << label(item.name[0, 60], :primary, 12_f32, grow: true)
        attachment << button("remove", "Remove", variant: :quiet) { @attachment = nil }
        @entity << attachment
      end
      @attachment_row = buttons = row
      render_attachment_buttons(buttons)
      @entity << buttons
      field = @composer ||= composer
      style = field[U::Style]
      field << style.with_layout(style.layout.with_height(@request > 0 ? 52_f32 : 76_f32))
      field << U::FocusId.new("agent:prompt")
      field << U::RequestFocus.new if @focus_prompt
      @focus_prompt = false
      @entity << field
      @entity << agent_selectors
      actions = row
      actions << mode_selector
      actions << label(composer_status, :muted, 12_f32, grow: true)
      actions << button("send", @working || !@queue.empty? ? "Queue" : "Send", variant: :primary) { submit }
      @entity << actions
    end

    private def composer_status : String
      status = @session.try(&.status) || "Ready"
      return status if @queue.empty?
      @working ? "#{status} · #{@queue.size} queued" : "Queue paused · #{@queue.size}"
    end

    private def render_queue : Nil
      height = {@queue.size, 2}.min * 32_f32
      list = U::Widgets.scroll_view(L::Style.new(height: L::Length.points(height), gap: 4_f32,
        min_width: 0_f32, shrink: 0_f32))
      steering = @session.try(&.interrupting?)
      list[U::Scroll].position.offset = 1_000_000_f32 unless steering
      @queue.each_with_index do |draft, index|
        controls = row
        title = (item = draft.attachment) ? "#{item.name} · #{draft.text}" : draft.text
        preview = title.strip.gsub(/\s+/, ' ')
        preview = "#{preview.each_grapheme.first(30).join.rstrip}…" if preview.size > 31
        summary = label(preview, :primary, 12_f32, grow: true)
        summary << U::Semantics.new(:status, title, test_id: "agent:queued-#{index}")
        # Multi-line prompts must not push their actions outside the row.
        style = summary[U::Style]
        summary << style.with_layout(style.layout.with_height(18_f32))
        controls << summary
        if steering && index == 0
          controls << label("Sending…", :muted, 12_f32)
        else
          controls << button("steer-#{index}", "Send now", variant: :quiet) { send_now(draft) } unless steering
          controls << button("unqueue-#{index}", "Remove", variant: :quiet) { @queue.delete(draft) }
        end
        list << controls
      end
      @entity << list
    end

    private def render_attachment_buttons(buttons : Entity) : Nil
      buttons.children.to_a.each &.kill!
      plan = @last_plan unless @mode.plan?
      visible = !sources.empty? || !!plan
      buttons << U::Shown.new(visible)
      return unless visible
      buttons << label("Attach", :muted, 12_f32, grow: true)
      sources.each do |source|
        kind = source.kind
        buttons << button(kind.to_s.downcase, kind.to_s, variant: :quiet) { attach(kind) }
      end
      if plan
        buttons << button("last-plan", "Plan", variant: :quiet) { set_attachment(Attachment.new("Last plan", plan)) }
      end
    end

    private def render_transcript(view : Entity) : Nil
      position = view[U::Scroll].position
      follow = position.offset + 12_f32 >= (@workspace.view.frame.try(&.scroll_limit(view)) || 0_f32)
      view.children.to_a.each &.kill!
      @drawn = Time.instant
      @seen = @session.try(&.revision) || 0_u64
      unless @adapter
        view << label("Connect an agent", :primary, 15_f32)
        view << paragraph("No ACP adapter found. Install agy, codex-acp or claude-agent-acp, or configure an executable in Settings. Sign in with the provider before using Workshop.")
      end
      if (session = @session) && (prompt = @prompt)
        render_messages(view, session, prompt)
      elsif @adapter
        @session.try(&.error).try { |error| view << paragraph(error, :destructive, id: "error") }
        view << label(@mode.plan? ? "Explore the project" : "Work on the project", :primary, 15_f32)
        if @mode.plan?
          view << paragraph("Inspect files, scenes and diagnostics. Plan can’t edit or run commands through Workshop.")
        elsif @mode.build?
          view << paragraph("Review edits and commands before they run. Bash can access files outside the project.")
        end
        view << paragraph("Switching between Plan, Build and YOLO starts a new chat.", :muted)
        view << paragraph("Use a trusted adapter. Project data may be sent to your provider.", :muted, size: 12_f32)
      end
      @notice.try { |message| view << paragraph(message, :primary) }
      position.offset = 1_000_000_f32 if follow
    end

    private def render_messages(view : Entity, session : Session, prompt : String) : Nil
      @history.each do |message|
        view << user_message(message.prompt, message.attachment)
        view << paragraph(message.reply) unless message.reply.empty?
      end
      view << user_message(prompt, @sent)
      @live = live = section
      view << live
      render_reply(live, session)
    end

    # Keep already-shaped messages and their layout caches while streaming.
    private def update_reply(view : Entity, session : Session) : Nil
      live = @live || return
      position = view[U::Scroll].position
      follow = position.offset + 12_f32 >= (@workspace.view.frame.try(&.scroll_limit(view)) || 0_f32)
      live.children.to_a.each &.kill!
      render_reply(live, session)
      @seen = session.revision
      @drawn = Time.instant
      position.offset = 1_000_000_f32 if follow
    end

    private def render_reply(view : Entity, session : Session) : Nil
      session.events.last(6).each { |event| view << paragraph(event, :muted, size: 12_f32) }
      unless session.reply.empty?
        view << paragraph(session.reply, id: "reply", size: 14_f32)
      end
      if error = session.error
        view << paragraph(error, :destructive, id: "error")
      end
      if warning = session.permissions.warning
        view << paragraph(warning, :destructive)
      end
    end

    private def user_message(text : String, context : String?) : Entity
      card = section(card: true)
      card << paragraph(context ? "You · #{context}" : "You", :primary, size: 12_f32)
      card << paragraph(text)
      card
    end
  end
end

require "./review"
require "./selectors"
