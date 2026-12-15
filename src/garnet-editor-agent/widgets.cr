require "garnet-scene-data/editor/workspace"

module Garnet::Editor::Agent
  # Use Workshop's stylesheet, focus handling and semantic controls.
  module Widgets
    alias U = Garnet::UI
    alias L = Garnet::Layout

    private def row(gap = 6_f32) : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center, gap: gap, shrink: 0_f32, min_width: 0_f32)))
    end

    private def section(*, card = false) : Entity
      group = U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: 6_f32, padding: card ? 10_f32 : 0_f32, shrink: 0_f32, min_width: 0_f32)))
      group << U::BoxStyle.new(fill: :background, radius: 5_f32) if card
      group
    end

    private def stream : Entity
      U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 10_f32))
    end

    private def label(text : String, color : Symbol = :foreground, size = 13_f32, *, id : String? = nil, grow = false) : Entity
      # Keep control characters in the original message for ACP and
      # accessibility, but give the font only printable text.
      display = text.gsub(/[\x00-\x09\x0b\x0c\x0e-\x1f\x7f-\x{9f}]/) { |char| char == "\t" ? "    " : "�" }
      item = U::Widgets.label(U::Label.new(display, @font, size, @workspace.view.theme.color(color)),
        U::Style.new(layout: L::Style.new(grow: grow ? 1_f32 : 0_f32, shrink: grow ? 1_f32 : 0_f32,
          basis: grow ? L::Length.points(0_f32) : nil, min_width: 0_f32, padding: 1_f32), clip: true))
      item << U::Semantics.new(:status, text, test_id: "agent:#{id}") if id
      item
    end

    private def paragraph(text : String, color : Symbol = :foreground, *, id : String? = nil, size = 13_f32) : Entity
      # Natural and minimum width measurements can put every grapheme on
      # its own line. Keep each label within the 4,096-line layout budget.
      return paragraph_row(text, color, size, id) if text.size < 4096
      group = U::Widgets.panel(U::Style.new(layout: L::Style.new(shrink: 0_f32, min_width: 0_f32)))
      group << U::Semantics.new(:status, text, test_id: "agent:#{id}") if id
      text.each_grapheme.each_slice(4095) do |chunk|
        group << paragraph_row(chunk.join, color, size)
      end
      group
    end

    private def paragraph_row(text : String, color : Symbol, size : Float32, id : String? = nil) : Entity
      holder = row
      holder << label(text, color, size, id: id, grow: true)
      holder
    end

    private PAPERCLIP = begin
      path = Garnet::Vector::Path.build do |pen|
        pen.move_to(15, 7)
        pen.line_to(8.6, 13.4)
        pen.curve_to(4.4, 17.6, -2, 11.2, 2.2, 7)
        pen.line_to(7.7, 1.5)
        pen.curve_to(10.6, -1.4, 15.2, 3.2, 12.3, 6.1)
        pen.line_to(6.5, 11.9)
        pen.curve_to(5, 13.4, 2.6, 11, 4.1, 9.5)
        pen.line_to(9.5, 4.1)
      end
      Garnet::Vector::Stroke.new(width: 1.4, cap: :round, join: :round).outline(path, 0.15)
    end

    # Only the name belongs in the visible and accessible transcript.
    # Queue rows have room for the icon alongside the prompt and actions.
    private def attachment_badge(name : String, id : String, *, draft = false, compact = false) : Entity
      title = name.gsub(/[\s\p{Cc}]+/, ' ').strip.presence || "Snapshot"
      icon = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: 14, height: 14, shrink: 0)))
      icon << U::Icon.new(PAPERCLIP, :primary)
      badge = icon
      unless compact
        badge = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center,
          min_width: 0, padding: 5, padding_left: 8, gap: 6, shrink: draft ? 1 : 0, grow: draft ? 1 : 0)))
        badge << U::BoxStyle.new(fill: draft ? :background : :surface, radius: 5_f32, border: U::Border.new(1_f32, :border))
        badge << icon
        parts = title.each_grapheme.to_a
        display = parts.size > 48 ? "#{parts.first(19).join}…#{parts.last(26).join}" : title
        caption = label(display, :foreground, 12_f32, grow: true)
        caption.delete(U::Semantics)
        badge << caption
      end
      badge << U::Semantics.new(:status, "Attached #{title}", test_id: "agent:#{id}")
      badge
    end

    private def button(id : String, title : String, *, variant : Symbol = :regular, current = false, grow = false, &action : ->) : Entity
      control = U::Widgets.button(U::Label.new(title, @font, 13_f32, @workspace.view.theme.color(:foreground)),
        U::Style.new(layout: L::Style.new(height: L::Length.points(28_f32), padding: 5_f32,
          grow: grow ? 1_f32 : 0_f32, basis: grow ? L::Length.points(0_f32) : nil,
          min_width: 0_f32, shrink: 0_f32), clip: true, rounded_clip: false))
      control << U::Semantics.new(:button, title, test_id: "agent:#{id}")
      control << U::CursorHint.new(:hand)
      control << Editor::Button.new
      control << U::Current.new if current
      case variant
      when :primary then control << Editor::Primary.new
      when :danger  then control << Editor::Danger.new
      when :quiet   then control << Editor::Quiet.new
      end
      control[U::Interactive].state.on(:click) do |event|
        event.defer do
          dispatch { action.call }
        end
      end
      control
    end

    private DISCLOSURE_DOWN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0)
      path.line_to(8, 0)
      path.line_to(4, 8)
      path.close
    end

    private CHEVRON_LEFT = Garnet::Vector::Path.build do |path|
      path.move_to(6, 0)
      path.line_to(0, 6)
      path.line_to(6, 12)
      path.line_to(7.5, 10.5)
      path.line_to(3, 6)
      path.line_to(7.5, 1.5)
      path.close
    end

    private def back_button(&action : ->) : Entity
      control = button("back", "Back to conversations", variant: :quiet, &action)
      control.delete(U::Caption)
      control << U::Style.new(layout: L::Style.new(direction: :row, align: :center, gap: 4, height: 28, padding: 4, shrink: 0))
      icon = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: 8, height: 12)))
      icon << U::Icon.new(CHEVRON_LEFT, :primary)
      control << icon
      control << label("Back", :primary)
      control
    end

    private def mode_selector : Entity
      selector("mode", "Agent mode", @mode.label, Mode.values.map(&.label), @mode.value, width: 112_f32) do |index|
        select_mode(Mode.values[index])
      end
    end

    private MENU_ITEM_HEIGHT = 28_f32
    private MENU_PAGE        =      8

    private def selector(id : String, title : String, caption : String, entries : Array(String), selected : Int32?,
                         *, width : Float32, load = false, &choose : Int32 ->) : Entity
      mode = id == "mode"
      trigger = U::Widgets.button(style: U::Style.new(layout: L::Style.new(direction: :row, align: :center,
        width: mode ? L::Length.points(78_f32) : nil, height: mode ? 28_f32 : 23_f32, padding: 4_f32,
        grow: mode ? 0_f32 : (id == "model" ? 1.35_f32 : 1_f32), basis: mode ? nil : L::Length.points(0),
        min_width: 0_f32, gap: 4_f32, shrink: 0_f32), clip: true))
      trigger << Editor::Button.new
      trigger << U::Semantics.new(:combo_box, title == caption ? title : "#{title}, #{caption}", test_id: "agent:#{id}")
      trigger << label(caption, size: mode ? 13_f32 : 12_f32, grow: true)
      arrow = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(5_f32))))
      arrow << U::Icon.new(DISCLOSURE_DOWN, :muted)
      trigger << arrow
      if @working || !@queue.empty?
        trigger << trigger[U::Style].with_enabled(false)
        return trigger
      end
      trigger << U::CursorHint.new(:hand)
      if load
        trigger[U::Interactive].state.on(:click) do |event|
          event.defer { dispatch { load_options(id) } }
        end
        return trigger
      end
      actions = entries.map_with_index do |name, index|
        U::MenuAction.new(U::Label.new(name, @font, 13_f32), -> { dispatch { choose.call(index) } })
      end
      menu = U::Widgets.dropdown_menu(@workspace.view.entity, trigger, actions, width: width)
      @menus[id] = menu
      prepare_menu(menu, selected, actions.size)
      trigger
    end

    private def prepare_menu(menu, selected, count) : Nil
      if count > MENU_PAGE
        menu << U::Style.new(layout: menu[U::Style].layout.with_height(MENU_PAGE * MENU_ITEM_HEIGHT), clip: true)
        menu << U::Scroll.new
      end
      menu.children.each_with_index do |item, index|
        item << U::Current.new if index == selected
        item << U::Style.new(layout: L::Style.new(height: MENU_ITEM_HEIGHT, padding: 4_f32, shrink: 0_f32, min_width: 0_f32), clip: true)
        next unless scroll = menu[U::Scroll]?
        # Spatial navigation only considers visible rows. Reveal the row
        # after/before the focus without moving targets under a pressed pointer.
        state = item[U::Interactive].state
        state.on(:focus) do
          next if state.pressed?
          first = (index + 2 - MENU_PAGE) * MENU_ITEM_HEIGHT
          last = (index - 1) * MENU_ITEM_HEIGHT
          scroll.position.offset = scroll.position.offset.clamp(first, last)
        end
      end
    end

    private def composer : Entity
      field = U::Widgets.text_field(@input, U::Style.new(layout: L::Style.new(
        height: L::Length.points(76_f32), min_width: 0_f32, padding: 8_f32, shrink: 0_f32),
        background: @workspace.view.theme.color(:background), rounded_clip: false))
      field << U::Semantics.new(:text_field, "Message the agent", test_id: "agent:prompt")
      field << U::SubmitOnEnter.new do
        dispatch { submit } unless @input.buffer.text.blank?
      end
      interaction = field[U::Interactive].state
      interaction.on(:pointer_down) { @pending_menu = nil }
      field << U::Bind.apply(-> { interaction.focused? }, -> { interaction.revision }) do |node, focused|
        node << U::BoxStyle.new(fill: :background, radius: 5_f32,
          border: U::Border.new(1_f32, focused ? :primary : :border))
      end
      field
    end
  end
end
