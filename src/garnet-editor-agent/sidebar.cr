require "./conversation"
require "./chat_index"

module Garnet::Editor::Agent
  # The list stays mounted underneath the chat during navigation. Only one
  # composer is ever mounted, even when several agents are running.
  class Sidebar
    include Widgets
    private WARM_PLANS = 3
    getter entity : Entity
    @font : Garnet::Text::FontFamily
    @adapters = [] of Adapter
    @conversations = [] of Conversation
    @active : Conversation?
    @list : Entity
    @rows : Entity
    @sheet : Entity
    @notice : String?
    @dirty = false
    getter index : ChatIndex

    def initialize(@workspace : Workspace, @context : Context)
      @font = @context.font
      @index = ChatIndex.new(@workspace.session ? @context.project_root : nil)
      @entity = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1, basis: 0, min_width: 0, min_height: 0), clip: true))
      @entity << Garnet::Name.new("agent:sidebar")
      @list = page("conversations", "Conversations")
      @sheet = page("chat", "Conversation")
      @entity << @list
      @entity << @sheet
      @sheet << @sheet[U::Style].with_display(false)
      begin
        @adapters = Adapter.discover(@context.project_root || raise ArgumentError.new("Missing project directory"))
      rescue ex
        @notice = ex.message
      end
      @rows = stream
      title = row
      title << label("Conversations", size: 16_f32, grow: true)
      title << button("new", "New chat", variant: :primary) { new_chat }
      @list << title
      @list << @rows
      @index.entries.each do |saved|
        next unless @adapters.any?(&.key.==(saved.adapter))
        @conversations << Conversation.new(self, @sheet, @workspace, @context, @adapters, saved)
      end
      render_list
    end

    private def page(id, name)
      full = L::Length.percent(100)
      view = U::Widgets.panel(U::Style.new(layout: L::Style.new(absolute: true, width: full, height: full,
        padding: 12, gap: 8, min_width: 0, min_height: 0), clip: true))
      view << U::BoxStyle.new(fill: :surface)
      view << U::Semantics.new(:navigation, name, test_id: "agent:#{id}")
      view
    end

    private def dispatch(&) : Nil
      yield
    end

    def toggle : Nil
      @active.try(&.dismiss_menus)
      @workspace.show_sidebar(!@workspace.sidebar_open?)
      @active.try(&.focus) if @workspace.sidebar_open?
    end

    def new_chat : Nil
      open(blank)
    end

    def blank : Conversation
      Conversation.new(self, @sheet, @workspace, @context, @adapters)
    end

    def open(conversation : Conversation) : Nil
      replacing = !@active.nil?
      leave_current
      @conversations.delete(conversation)
      @conversations.unshift(conversation)
      @active = conversation
      conversation.open
      release_idle_plans
      slide(entering: true) unless replacing
    end

    private def leave_current(*, discard = false) : Nil
      current = @active || return
      current.leave
      if discard || current.empty?
        @conversations.delete(current)
        current.close
      end
      @active = nil
    end

    def back(*, discard = false) : Nil
      leave_current(discard: discard)
      release_idle_plans
      render_list
      slide(entering: false)
    end

    def forget_approvals(adapter : Adapter) : String?
      @conversations.each do |chat|
        chat.session.try(&.permissions.forget_session) if chat.adapter == adapter
      end
      root = @context.project_root || return
      grants = adapter.permissions(root, :build)
      grants.forget
      grants.warning
    end

    def other_needs_review?(current : Conversation) : Bool
      @conversations.any? { |chat| !chat.same?(current) && chat.needs_review? }
    end

    def other_running_yolo?(current : Conversation) : Bool
      @conversations.any? { |chat| !chat.same?(current) && chat.running_yolo? }
    end

    def background_changed : Nil
      @dirty = true
    end

    private def release_idle_plans : Nil
      count = 0
      @conversations.each do |chat|
        next unless chat.idle_plan?
        count += 1
        chat.release_idle_plan if count > WARM_PLANS
      end
    end

    def poll : Nil
      @conversations.each(&.poll)
      return unless @dirty
      @dirty = false
      release_idle_plans
      if active = @active
        active.update_heading
      else
        render_list
      end
    end

    def close : Nil
      @entity[U::Retained]?.try(&.scope.close)
      @conversations.each(&.close)
      @conversations.clear
      @active = nil
    end

    def can_attach?(kind : AttachmentKind) : Bool
      if active = @active
        return active.can_attach?(kind)
      end
      !@adapters.empty? && @workspace.plugins.mode(@workspace.mode).mode.attachment_sources.any?(&.kind.==(kind))
    end

    def attach(kind : AttachmentKind) : Nil
      return unless can_attach?(kind)
      @workspace.show_sidebar(true)
      new_chat unless @active
      @active.try &.attach(kind)
    end

    private def render_list : Nil
      @dirty = false
      @rows.children.to_a.each &.kill!
      @notice.try { |notice| @rows << paragraph(notice, :destructive) }
      if @conversations.empty?
        @rows << paragraph("No conversations yet", :muted, id: "empty")
      end
      @conversations.each_with_index do |chat, index|
        @rows << conversation_row(chat, index)
      end
    end

    private def conversation_row(chat, index)
      name = chat.title
      status = [chat.adapter.try(&.label), chat.mode.label, chat.activity].compact.join(" · ")
      control = U::Widgets.button(style: U::Style.new(layout: L::Style.new(
        min_width: 0, height: 60, padding: 9, gap: 3, shrink: 0), clip: true))
      control << U::Semantics.new(:button, "#{name}, #{status}", test_id: "agent:conversation-#{index}")
      control << U::CursorHint.new(:hand)
      control << Editor::Button.new
      control << label(name.size > 39 ? "#{name.each_grapheme.first(38).join}…" : name, size: 14_f32, grow: true)
      color = chat.running_yolo? ? :destructive : (chat.needs_review? ? :primary : :muted)
      control << label(status, color, 12_f32, grow: true)
      control[U::Interactive].state.on(:click) { |event| event.defer { open(chat) } }
      control
    end

    # This scope exists only for the slide, so an idle sidebar never keeps
    # the Workshop frame clock running. The list cannot be hit through a page.
    private def slide(*, entering : Bool) : Nil
      @entity[U::Retained]?.try(&.scope.close)
      @list << @list[U::Style].with_display(true).with_enabled(false)
      @sheet << @sheet[U::Style].with_display(true).with_enabled(false)
      clock = U::Scope.new
      @entity << U::Retained.new(clock)
      elapsed = Time::Span.zero
      clock.on_frame do |delta|
        elapsed += delta
        t = (elapsed.total_milliseconds / 190).clamp(0.0, 1.0)
        width = @entity[U::Box]?.try(&.rect.width) || 0_f32
        distance = entering ? (1 - t) ** 3 : 1 - (1 - t) ** 3
        style = @sheet[U::Style]
        @sheet << style.with_layout(style.layout.with_position(x: width * distance))
        next if t < 1 && width > 0 && @workspace.sidebar_open?
        clock.close
        @entity.delete(U::Retained)
        finish_slide
      end
    end

    private def finish_slide : Nil
      open = !@active.nil?
      @list << @list[U::Style].with_display(!open).with_enabled(!open)
      style = @sheet[U::Style]
      @sheet << style.with_layout(style.layout.with_position(x: 0)).with_display(open).with_enabled(open)
      if active = @active
        active.focus
      else
        @sheet.children.to_a.each &.kill!
      end
    end
  end
end
