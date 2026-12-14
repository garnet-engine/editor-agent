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
    @mode_menu : Entity?
    @dispatching = false
    @focus_prompt = false
    @attachment : Attachment?
    @last_plan : String?
    @notice : String?
    @history = Deque(Message).new
    @prompt : String?
    @sent : String?
    @seen = 0_u64
    @request = 0_u64
    @part = 0
    @working = false
    @drawn = Time.instant

    def initialize(@workspace : Workspace, context : Context)
      @font = context.font
      @root = context.project_root || raise ArgumentError.new("Missing project directory")
      @input = U::TextField.new("", @font, 14_f32, max_bytes: 65536, multiline: true)
      @entity = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32,
        padding: 12_f32, gap: 10_f32, min_width: 0_f32, min_height: 0_f32), clip: true))
      @entity << Garnet::Name.new("agent:sidebar")
      @entity << U::BoxStyle.new(fill: :surface)
      begin
        @adapters = Adapter.discover(@root)
        @adapter = @adapters.first?
      rescue ex
        @notice = ex.message
      end
      render
    end

    def toggle : Nil
      @mode_menu.try { |menu| menu << U::Shown.new(false) }
      @workspace.show_sidebar(!@workspace.sidebar_open?)
      @composer.try { |field| field << U::RequestFocus.new } if @workspace.sidebar_open?
    end

    def poll : Nil
      session = @session || return
      session.poll
      request = session.permissions.request_id
      if request != @request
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
      clear_mode_menu
      @session.try &.close
      @session = nil
    end

    def attach_selection : Nil
      @workspace.show_sidebar(true)
      dispatch do
        text = @workspace.code_pane.active_buffer.try(&.selected_text).try(&.presence)
        nodes = @workspace.selected_ids
        if !nodes.empty? && (@workspace.mode != "code" || !text)
          attach("Scene selection", nodes.to_json)
        elsif text
          attach("Selection · #{source_name}", text)
        else
          @notice = "Select some code or a scene node first."
        end
      end
    end

    def attach_diagnostics : Nil
      @workspace.show_sidebar(true)
      dispatch do
        items = @workspace.code_pane.editor.diagnostics
        if items.empty?
          @notice = "No diagnostics in the active code file."
        else
          attach("Diagnostics · #{source_name}", items.map { |diag| "#{diag.line + 1} · #{diag.severity} · #{diag.message}" }.join('\n'))
        end
      end
    end

    def attach_file : Nil
      @workspace.show_sidebar(true)
      dispatch do
        pane = @workspace.code_pane
        file = pane.active_path || raise ArgumentError.new("Open a text file in Code first.")
        files = Files.new(@root, pane)
        attach(files.relative(files.path(file)), files.read(file))
      end
    end

    private def source_name : String
      path = @workspace.code_pane.active_path || return "Untitled"
      files = Files.new(@root)
      files.relative(files.path(path))
    end

    private def attach(name : String, text : String) : Nil
      raise ArgumentError.new("Select less than 64 KiB of text.") if text.bytesize > 65536
      @attachment = Attachment.new(name, text)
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
      if fresh
        @attachment = nil
        @last_plan = nil
        @input.buffer.replace_all("")
      end
    end

    private def start_session : Session
      adapter = @adapter || raise ArgumentError.new("Choose an installed ACP adapter in Settings.")
      @session.try { |session| @session = nil if session.closed? }
      @session ||= Session.new(@workspace, adapter, @mode)
    end

    private def submit : Nil
      text = @input.buffer.text
      raise ArgumentError.new("Enter a message to send.") if text.blank?
      if (previous = @prompt) && (session = @session)
        @history.shift if @history.size >= 12
        @history << Message.new(previous, session.reply, @sent)
      end
      start_session.submit(text, @attachment)
      @prompt = text
      @sent = @attachment.try(&.name)
      @attachment = nil
      @input.buffer.replace_all("")
    end

    private def render : Nil
      clear_mode_menu
      @entity.children.to_a.each &.kill!
      @chat = nil
      @live = nil
      @composer = nil
      session = @session
      @request = session.try(&.permissions.request_id) || 0_u64
      @seen = session.try(&.revision) || 0_u64
      @working = !!session.try(&.busy?)
      render_title
      if session && (request = session.permissions.pending)
        render_review(session, request)
      elsif @page.confirm?
        render_confirmation
      elsif @page.settings?
        render_settings
      else
        render_chat
      end
    end

    private def render_title : Nil
      top = row
      top << label("Agent", size: 16_f32, grow: true)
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
          reset(fresh: true) unless @adapter == adapter
          @adapter = adapter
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
    private def clear_mode_menu : Nil
      @mode_menu.try &.kill!
      @mode_menu = nil
    end

    private def select_mode(mode : Mode) : Nil
      return if mode == @mode
      dispatch do
        @focus_prompt = true
        mode.yolo? ? (@page = Page::Confirm) : reset(mode)
      end
    end

    private def render_chat : Nil
      if @working
        @entity << paragraph("#{@mode.label} · #{@adapter.try(&.label)} · #{@session.try(&.status)}", :primary)
      end
      if @mode.yolo?
        @entity << paragraph("YOLO · Real commands and writes run without approval.", :destructive, id: "warning")
      end
      @chat = view = stream
      @entity << view
      render_transcript(view)
      if @attachment
        attachment = row
        attachment << label(@attachment.try(&.name).to_s[0, 60], :primary, 12_f32, grow: true)
        attachment << button("remove", "Remove", variant: :quiet) { @attachment = nil }
        @entity << attachment
      end
      if @adapter && !@working
        attach_buttons = row
        attach_buttons << label("Attach", :muted, 12_f32, grow: true)
        attach_buttons << button("file", "File", variant: :quiet) { attach_file }
        attach_buttons << button("selection", "Selection", variant: :quiet) { attach_selection }
        attach_buttons << button("diagnostics", "Diagnostics", variant: :quiet) { attach_diagnostics }
        if !@mode.plan? && (plan = @last_plan)
          attach_buttons << button("last-plan", "Plan", variant: :quiet) { attach("Last plan", plan) }
        end
        @entity << attach_buttons
        @composer = field = composer
        field << U::FocusId.new("agent:prompt")
        field << U::RequestFocus.new if @focus_prompt
        @focus_prompt = false
        @entity << field
        actions = row
        actions << mode_selector
        actions << label("#{@adapter.try(&.label).to_s[0, 24]} · #{@session.try(&.status) || "Ready"}", :muted, 12_f32, grow: true)
        actions << button("send", "Send", variant: :primary) { submit }
        @entity << actions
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
        view << label(@mode.plan? ? "Explore the project" : "Work on the project", :primary, 15_f32)
        if @mode.plan?
          view << paragraph("Inspect files, scenes and diagnostics. Plan can’t edit or run commands through Workshop.")
        elsif @mode.build?
          view << paragraph("Review edits and commands before they run. Bash can access files outside the project.")
        end
        view << paragraph("A new mode starts a fresh conversation. Attach a selection to include its current text.", :muted)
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
