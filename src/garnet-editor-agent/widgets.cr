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

    private def mode_selector : Entity
      trigger = U::Widgets.button(style: U::Style.new(layout: L::Style.new(direction: :row, align: :center,
        width: L::Length.points(78_f32), height: L::Length.points(28_f32), padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
      trigger << Editor::Button.new
      trigger << U::CursorHint.new(:hand)
      trigger << U::Semantics.new(:combo_box, "Agent mode, #{@mode.label}", test_id: "agent:mode")
      trigger << label(@mode.label, grow: true)
      arrow = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(5_f32))))
      arrow << U::Icon.new(DISCLOSURE_DOWN, :muted)
      trigger << arrow
      if @working || !@queue.empty?
        trigger << trigger[U::Style].with_enabled(false)
        return trigger
      end
      actions = Mode.values.map do |mode|
        U::MenuAction.new(U::Label.new(mode.label, @font, 13_f32), -> { select_mode(mode) })
      end
      @mode_menu = menu = U::Widgets.dropdown_menu(@workspace.view.entity, trigger, actions, width: 112_f32)
      menu.children.each_with_index { |item, index| item << U::Current.new if index == @mode.value }
      trigger
    end

    private def composer : Entity
      field = U::Widgets.text_field(@input, U::Style.new(layout: L::Style.new(
        height: L::Length.points(76_f32), min_width: 0_f32, padding: 8_f32, shrink: 0_f32),
        background: @workspace.view.theme.color(:background), rounded_clip: false))
      field << U::Semantics.new(:text_field, "Message the agent", test_id: "agent:prompt")
      interaction = field[U::Interactive].state
      field << U::Bind.apply(-> { interaction.focused? }, -> { interaction.revision }) do |node, focused|
        node << U::BoxStyle.new(fill: :background, radius: 5_f32,
          border: U::Border.new(1_f32, focused ? :primary : :border))
      end
      field
    end
  end
end
