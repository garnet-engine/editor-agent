require "./session"
require "./widgets"
require "./markdown"

module Garnet::Editor::Agent
  # One conversation owns its composer, pending turns and ACP process.
  # Only the front conversation may draw into the shared chat page.
  class Conversation
    include Widgets
    getter adapter : Adapter?
    getter mode = Mode::Plan
    getter session : Session?
    getter? visible = false
    @title : String?
    @scroll_offset : Float32?

    private enum Page
      Chat
      Settings
      Confirm
      Forget
    end

    # Separate instances let the user remove or promote one of two identical
    # prompts without affecting the other, even after a queue redraw.
    private class Draft
      getter text : String, attachments : Attachments

      def initialize(@text, @attachments)
      end
    end

    @queue = [] of Draft
    @page = Page::Chat
    @input : U::TextField
    @font : Garnet::Text::FontFamily
    @root : String
    @chat : Entity?
    @live : Entity?
    @reply_view : Markdown?
    @composer : Entity?
    @menus = {} of String => Entity
    @pending_menu : Tuple(String, UInt64)?
    @settings : Editor::Settings
    @preferences = Preferences.new
    @shown_options : Options?
    @dispatching = false
    @focus_prompt = false
    @attachments = Attachments.new
    @next_reference = 1
    @link_warning : Entity?
    @attachment_row : Entity?
    @rendered_mode : Tuple(String, String?)?
    @last_plan : String?
    @notice : String?
    @heading : Entity?
    @attention : Entity?
    @background_yolo : Entity?
    @remember_turn = false
    @history = Deque(Message).new
    @prompt : String?
    @sent = [] of AttachmentLink
    @seen = 0_u64
    @request = 0_u64
    @part = 0
    @working = false
    @last_status : String?
    @drawn = Time.instant

    def initialize(@sidebar : Sidebar, @entity : Entity, @workspace : Workspace, context : Context, @adapters : Array(Adapter),
                   @saved : SavedChat? = nil)
      @font = context.font
      @settings = context.settings
      @root = context.project_root || raise ArgumentError.new("Missing project directory")
      @input = U::TextField.new("", @font, 14_f32, max_bytes: 65536, multiline: true)
      if saved = @saved
        @title = saved.title
        @adapter = @adapters.find!(&.key.==(saved.adapter))
      else
        preferred = @settings["garnet.agent", "adapter"].try(&.as_s?)
        @adapter = @adapters.find(&.key.==(preferred)) || @adapters.first?
        @preferences = preferences_for(@adapter)
      end
    end

    def open : Nil
      @visible = true
      @focus_prompt = true
      start_session.connect if @saved && !@session
      render
    end

    def dismiss_menus : Nil
      @pending_menu = nil
      @menus.each_value { |menu| menu << U::Shown.new(false) }
    end

    def focus : Nil
      @composer.try { |field| field << U::RequestFocus.new }
    end

    def leave : Nil
      if view = @chat
        offset = view[U::Scroll].position.offset
        limit = @workspace.view.frame.try(&.scroll_limit(view)) || 0_f32
        @scroll_offset = offset + 12_f32 < limit ? offset : nil
      end
      @visible = false
      @heading = @attention = @background_yolo = nil
      @pending_menu = nil
      clear_menus
      @composer = @attachment_row = @chat = @live = nil
      @reply_view = nil
    end

    def empty? : Bool
      !@saved && !@prompt && @attachments.empty? && @queue.empty? && @input.buffer.text.blank?
    end

    def title : String
      @title || @input.buffer.text.presence.try { |text| preview(text) } || @attachments.values.first?.try(&.name) || "New chat"
    end

    private def preview(text)
      text.strip.gsub(/\s+/, ' ').each_grapheme.first(80).join
    end

    def needs_review? : Bool
      @request > 0
    end

    def running_yolo? : Bool
      @mode.yolo? && @working
    end

    # Only a recoverable, finished Plan session can be released. Drafts
    # and the visible history survive even if a provider later expires it.
    def idle_plan? : Bool
      !@visible && @mode.plan? && !!@saved && @queue.empty? && !!@session.try(&.can_continue?)
    end

    def release_idle_plan : Nil
      return unless idle_plan?
      if (prompt = @prompt) && (session = @session)
        keep(Message.new(prompt, session.reply, @sent))
        @prompt = nil
        @sent = [] of AttachmentLink
      end
      close
    end

    def activity : String?
      return "Approval needed" if needs_review?
      return composer_status if @working || !@queue.empty?
      return "Draft" unless @attachments.empty? && @input.buffer.text.blank?
      @last_status unless @last_status == "Ready"
    end

    def poll : Nil
      refresh_attachment_row if @visible && @rendered_mode != attachment_key
      session = @session || return
      session.poll
      if history = session.take_history
        @history = history unless history.empty?
        # Reopening an older chat must not change defaults for new chats.
        @preferences = session.preferences
      end
      remember(session)
      sync_preferences(session)
      if @working && !session.busy? && session.can_continue? && !@queue.empty?
        dispatch { send_next }
        return
      end
      refresh_session(session)
      show_pending_menu(session) unless session.busy?
    end

    private def remember(session : Session) : Nil
      return unless @remember_turn
      return unless (adapter = @adapter) && (name = @title) && (id = session.saved_id)
      @remember_turn = false
      @saved = saved = SavedChat.new(adapter.key, id, name)
      @sidebar.index.remember(saved)
    rescue IO::Error
      @notice = "Could not save a reference to this chat."
    end

    private def refresh_session(session : Session) : Nil
      request = session.permissions.request_id
      if request != @request || @last_status != session.status || @shown_options != session.options
        @workspace.show_sidebar(true) if request > 0 && request != @request
        @part = 0
        render
      elsif @working != session.busy? || @seen != session.revision
        if @working != session.busy? || !session.busy?
          render
        elsif showing_reply?
          @chat.try { |view| update_reply(view, session) }
        end
      end
    end

    private def showing_reply? : Bool
      @visible && !needs_review? && @workspace.sidebar_open? && Time.instant - @drawn > 80.milliseconds
    end

    def close : Nil
      @pending_menu = nil
      clear_menus
      @session.try &.close
      @session = nil
    end

    private def attachment_key
      id = @workspace.mode
      {id, @workspace.plugins.mode(id).mode.attachment_variant}
    end

    private def sources : Array(AttachmentSource)
      @workspace.plugins.mode(@workspace.mode).mode.attachment_sources
    end

    # Leave the draft, transcript position and pending approvals intact.
    private def refresh_attachment_row : Nil
      @rendered_mode = attachment_key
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
      item = Session.checked_attachment(snapshot, Files.new(@root), @workspace.profile_session_path)
      existing = @attachments.key_for?(item)
      unless existing
        items = @attachments.merge({@next_reference => item})
        Session.check_limit(items)
        @attachments = items
        @next_reference += 1
      end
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

    # A permission, adapter or legacy model change needs a new session.
    # Transfer just the draft. Keep the old process and grants with its chat.
    private def reset(mode : Mode = :plan, adapter : Adapter? = @adapter, *, connect : Preferences? = nil) : Nil
      @page = Page::Chat
      plan = @last_plan
      plan = @session.try(&.reply.presence) || @history.last?.try(&.reply.presence) if @mode.plan?
      same = adapter == @adapter
      preferences = same ? @preferences : preferences_for(adapter)
      target = (@prompt || @saved) ? @sidebar.blank : self
      target.prepare(mode, adapter, preferences, @input, @attachments, @next_reference, same ? plan : nil, connect)
      unless target.same?(self)
        @input = U::TextField.new("", @font, 14_f32, max_bytes: 65536, multiline: true)
        @attachments = Attachments.new
        @next_reference = 1
        @sidebar.open(target)
      end
    end

    protected def prepare(mode, adapter, preferences, input, attachments, next_reference, plan, connect) : Nil
      close
      @mode, @adapter, @preferences = mode, adapter, preferences
      @input, @attachments, @next_reference, @last_plan = input, attachments, next_reference, plan
      @focus_prompt = true
      if connect && adapter
        @session = replacement = Session.new(@workspace, adapter, @mode, preferences: connect)
        replacement.connect
      end
    end

    private def start_session : Session
      adapter = @adapter || raise ArgumentError.new("Choose an installed ACP adapter in Settings.")
      @session.try { |session| @session = nil if session.closed? }
      @session ||= Session.new(@workspace, adapter, @mode, preferences: @preferences, restore_id: @saved.try(&.session))
    end

    private def submit : Nil
      text = @input.buffer.text
      raise ArgumentError.new("Enter a message to send.") if text.blank?
      @pending_menu = nil
      draft = Draft.new(text, @attachments)
      if @working || !@queue.empty?
        @queue << draft
      else
        send_draft(draft)
      end
      @attachments = Attachments.new
      @next_reference = 1
      @input.buffer.replace_all("")
      @focus_prompt = true
    end

    private def send_draft(draft : Draft) : Nil
      if (previous = @prompt) && (session = @session)
        message = Message.new(previous, session.reply, @sent)
      end
      session = start_session
      session.submit(draft.text, draft.attachments)
      raise ArgumentError.new(session.error || "Could not start agent") if session.closed?
      keep(message) if message
      @prompt = draft.text
      @title ||= preview(draft.text)
      @remember_turn = true
      @sent = links_for(draft.attachments)
    end

    private def keep(message : Message) : Nil
      @history.shift if @history.size >= Replay::LIMIT
      @history << message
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
      draft.attachments.each_value { |item| Session.checked_attachment(item, Files.new(@root), @workspace.profile_session_path) }
      @queue.delete(draft)
      @queue.unshift(draft)
      if (session = @session) && session.busy?
        session.interrupt
      else
        send_next
      end
    end

    private def render : Nil
      session = @session
      @request = session.try(&.permissions.request_id) || 0_u64
      @seen = session.try(&.revision) || 0_u64
      @working = !!session.try(&.busy?)
      @shown_options = session.try(&.options)
      @last_status = session.try(&.status)
      return @sidebar.background_changed unless @visible
      @rendered_mode = attachment_key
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
      @reply_view = nil
      @attachment_row = nil
      request = session.try(&.permissions.pending)
      render_title(request)
      if @page.forget?
        render_forget
      elsif @page.confirm?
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
      @heading = @attention = @background_yolo = nil
      top << back_button { @sidebar.back } if @page.chat?
      if request
        top << label("Build · #{request.name}", :primary, 15_f32, grow: true)
      elsif @page.chat?
        top << (@heading = label("Agent", size: 16_f32, grow: true))
        top << (@attention = label("Approval needed", :primary, 13_f32, id: "background-review", grow: true))
        top << (@background_yolo = label("YOLO running", :destructive, 13_f32, id: "background-yolo", grow: true))
        update_heading
      else
        top << label(@page.settings? ? "Settings" : "Agent", size: 16_f32, grow: true)
      end
      if @working
        top << button("stop", "Stop", variant: :danger) { @session.try &.cancel }
      elsif @page.chat?
        top << button("new", "New chat", variant: :quiet) { @sidebar.new_chat }
        top << button("settings", "Settings", variant: :quiet) { @page = Page::Settings }
      end
      @entity << top
    end

    # A request from another conversation should be discoverable without
    # switching away from the user's draft or capturing the keyboard.
    def update_heading : Nil
      heading, attention = @heading, @attention
      return unless heading && attention
      pending = @sidebar.other_needs_review?(self)
      yolo = @sidebar.other_running_yolo?(self)
      heading << U::Shown.new(!pending && !yolo)
      attention << U::Shown.new(pending)
      @background_yolo.try { |notice| notice << U::Shown.new(yolo) }
    end

    private def render_forget : Nil
      view = stream
      view << label("Remove this conversation?", :destructive, 16_f32)
      view << paragraph(title)
      view << paragraph("This closes the chat and removes its draft and queued messages from Workshop. The provider keeps its own history.", :muted)
      @notice.try { |message| view << paragraph(message, :destructive) }
      @entity << view
      actions = row
      actions << button("back", "Cancel", grow: true) { @page = Page::Chat }
      actions << button("confirm-forget", "Remove", variant: :danger, grow: true) do
        @saved.try { |chat| @sidebar.index.forget(chat) }
        @sidebar.back(discard: true)
      end
      @entity << actions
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
          @notice = @sidebar.forget_approvals(adapter) || "Approvals cleared."
        end
      end
      @notice.try { |message| view << paragraph(message, :primary) }
      @entity << view
      actions = row
      actions << button("back", "Back", grow: true) { @page = Page::Chat }
      unless empty?
        actions << button("forget-chat", "Remove from list", variant: :danger) { @page = Page::Forget }
      end
      @entity << actions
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
      if offset = @scroll_offset
        view[U::Scroll].position.offset = offset
        @scroll_offset = nil
      end
    end

    private def render_composer : Nil
      render_queue unless @queue.empty?
      @link_warning = warning = paragraph("This reference is no longer available.", :muted, id: "reference-error", size: 12_f32)
      warning << U::Shown.new(false)
      @entity << warning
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
      @entity << attachment_flow(links_for(@attachments), draft: true) unless @attachments.empty?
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
      height = @queue.size == 1 && @queue.first.attachments.size <= 2 ? 32_f32 : 64_f32
      list = U::Widgets.scroll_view(L::Style.new(height: L::Length.points(height), gap: 4_f32,
        min_width: 0_f32, shrink: 0_f32))
      steering = @session.try(&.interrupting?)
      list[U::Scroll].position.offset = 1_000_000_f32 unless steering
      @queue.each_with_index do |draft, index|
        controls = row
        preview = draft.text.strip.gsub(/\s+/, ' ')
        preview = "#{preview.each_grapheme.first(30).join.rstrip}…" if preview.size > 31
        summary = label(preview, :primary, 12_f32, grow: true)
        summary << U::Semantics.new(:status, draft.text, test_id: "agent:queued-#{index}")
        # Multi-line prompts must not push their actions outside the row.
        style = summary[U::Style]
        summary << style.with_layout(style.layout.with_height(18_f32))
        controls << summary
        # On a narrow panel, three or more icons would crowd the prompt
        # out of its row. Keep them together below it in the same scroller.
        footer = draft.attachments.size > 2 ? row : nil
        unless draft.attachments.empty?
          refs = links_for(draft.attachments)
          links = navigation(refs)
          refs.each do |item|
            (footer || controls) << attachment_badge(item, "queued-attachment-#{index}", links, compact: true)
          end
        end
        if steering && index == 0
          controls << label("Sending…", :muted, 12_f32)
        else
          controls << button("steer-#{index}", "Send now", variant: :quiet) { send_now(draft) } unless steering
          controls << button("unqueue-#{index}", "Remove", variant: :quiet) { @queue.delete(draft) }
        end
        list << controls
        list << footer if footer
      end
      @entity << list
    end

    private def render_attachment_buttons(buttons : Entity) : Nil
      buttons.children.to_a.each &.kill!
      plan = @last_plan unless @mode.plan?
      available = sources
      visible = !available.empty? || !!plan
      buttons << U::Shown.new(visible)
      return unless visible
      buttons << label("Attach", :muted, 12_f32, grow: true)
      available.each do |source|
        kind = source.kind
        buttons << button(kind.to_s.downcase, kind.to_s, variant: :quiet) { attach(kind) }
      end
      if plan
        buttons << button("last-plan", "Plan", variant: :quiet) { set_attachment(Attachment.new("Last plan", plan)) }
      end
    end

    private def render_transcript(view : Entity) : Nil
      @reply_view = nil
      position = view[U::Scroll].position
      follow = position.offset + 12_f32 >= (@workspace.view.frame.try(&.scroll_limit(view)) || 0_f32)
      view.children.to_a.each &.kill!
      @drawn = Time.instant
      @seen = @session.try(&.revision) || 0_u64
      unless @adapter
        view << label("Connect an agent", :primary, 15_f32)
        view << paragraph("No ACP adapter found. Install agy, codex-acp or claude-agent-acp, or configure an executable in Settings. Sign in with the provider before using Workshop.")
      end
      @history.each do |message|
        view << user_message(message.prompt, message.references) unless message.references.empty? && message.prompt.empty?
        unless message.reply.empty?
          reply = Markdown.new(@workspace, links: navigation(message.references))
          reply.update(message.reply)
          view << reply.entity
        end
      end
      if (session = @session) && (prompt = @prompt)
        render_messages(view, session, prompt)
      elsif @adapter
        render_intro(view)
      end
      @notice.try { |message| view << paragraph(message, :primary) }
      position.offset = 1_000_000_f32 if follow
    end

    private def render_intro(view : Entity) : Nil
      if error = @session.try(&.error)
        view << paragraph(error, :destructive, id: "error")
      end
      if @saved
        return if error || !@history.empty?
        view << paragraph(@working ? "Opening conversation…" : "The adapter returned no earlier messages.", :muted)
        return
      end
      view << label(@mode.plan? ? "Explore the project" : "Work on the project", :primary, 15_f32)
      if @mode.plan?
        view << paragraph("Inspect files, scenes and diagnostics. Plan can’t edit or run commands through Workshop.")
      elsif @mode.build?
        view << paragraph("Review edits and commands before they run. Bash can access files outside the project.")
      end
      view << paragraph("Switching between Plan, Build and YOLO starts a new chat.", :muted)
      view << paragraph("Use a trusted adapter. Project data may be sent to your provider.", :muted, size: 12_f32)
    end

    private def render_messages(view : Entity, session : Session, prompt : String) : Nil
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
      @reply_view.try { |reply| live.delete(reply.entity) }
      live.children.to_a.each &.kill!
      render_reply(live, session)
      @seen = session.revision
      @drawn = Time.instant
      position.offset = 1_000_000_f32 if follow
    end

    private def render_reply(view : Entity, session : Session) : Nil
      session.events.last(6).each { |event| view << paragraph(event, :muted, size: 12_f32) }
      unless session.reply.empty?
        reply = @reply_view ||= Markdown.new(@workspace, live: true, links: navigation(@sent))
        reply.update(session.reply)
        view << reply.entity
      end
      if error = session.error
        view << paragraph(error, :destructive, id: "error")
      end
      if warning = session.permissions.warning
        view << paragraph(warning, :destructive)
      end
    end

    private def user_message(text : String, references : Array(AttachmentLink)) : Entity
      card = section(card: true)
      card << paragraph("You", :primary, size: 12_f32)
      card << prompt_text(text, references) unless text.empty?
      card << attachment_flow(references) unless references.empty?
      card
    end
  end
end

require "./attachment_views"
require "./review"
require "./selectors"
