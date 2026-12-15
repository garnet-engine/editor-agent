module Garnet::Editor::Agent
  class Conversation
    private def links_for(items : Attachments)
      items.map { |number, item| AttachmentLink.new(number, item.name, item.target) }
    end

    private def navigation(references)
      Links.new(@workspace, references, ->(opened : Bool) {
        @link_warning.try { |notice| notice << U::Shown.new(!opened) unless notice.dead? }
        nil
      })
    end

    private def prompt_text(text, references)
      return paragraph(text) unless text.includes?("](") && text.bytesize <= 8192
      inline = MarkdownInline.new(@workspace.view.theme.color(:primary))
      spans = inline.prompt(text)
      return paragraph(text) unless spans.any?(&.style.link)
      rich = U::RichLabel.new(spans, @font, 13, @workspace.view.theme.color(:foreground), wrap_long_words: true)
      links = navigation(references)
      holder = row
      style = U::Style.new(layout: L::Style.new(grow: 1, basis: 0, min_width: 0), clip: true)
      holder << U::Widgets.rich_text(rich, style) { |target| links.open(target) }
      holder
    end

    private def attachment_flow(refs, *, draft = false)
      flow = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center,
        gap: 6, wrap: true, shrink: 0, min_width: 0, padding_top: draft ? 0 : 4)))
      links = navigation(refs)
      refs.each do |item|
        if draft
          group = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center,
            gap: 2, min_width: 0, max_width: L::Length.percent(100))))
          group << attachment_badge(item, "draft-attachment", links)
          group << attachment_action("insert-reference-#{item.number}", "##{item.number}", "Insert reference to #{item.name}") { insert_reference(item) }
          group << attachment_action("remove", "×", "Remove #{item.name}") { @attachments.delete(item.number) }
          flow << group
        else
          flow << attachment_badge(item, "attachment", links)
        end
      end
      return flow unless draft && refs.size > 2
      # Use available space for wrapped rows, but keep the composer and
      # actions accessible in short windows.
      view = U::Widgets.scroll_view(L::Style.new(max_height: L::Length.percent(25), min_width: 0, shrink: 0))
      view[U::Scroll].position.offset = 1_000_000_f32
      view << flow
      view
    end

    private def attachment_action(id, text, description, &action : ->)
      control = button(id, text, variant: :quiet, &action)
      control << U::Semantics.new(:button, description, test_id: "agent:#{id}")
      control << Editor::FieldDoc.new(description)
      control
    end

    private def insert_reference(item) : Nil
      title = item.name.gsub(/\s+/, " ").gsub(/[\\\[\]\x60*_~]/) { |char| "\\#{char}" }
      @input.buffer.commit("[#{title}](##{item.number})")
      @focus_prompt = true
    end

    # Preserve the beginning of the description and the filename suffix.
    # Variable-width text can overflow even with a small character count.
    private def badge_caption(title, draft)
      limit = draft ? 175_f32 : 212_f32
      constraints = L::Constraints.new(nil, nil, false, false)
      parts = title.each_grapheme.to_a
      count = {parts.size, 36}.min
      loop do
        prefix = count // 3
        text = count == parts.size ? title : "#{parts.first(prefix).join}…#{parts.last(count - prefix).join}"
        return text if count <= 4 || U::Label.new(text, @font, 12_f32).measure(constraints).width <= limit
        count -= 3
      end
    end

    private def attachment_badge(item, id, links, *, compact = false) : Entity
      title = item.name.gsub(/[\s\p{Cc}]+/, ' ').strip.presence || "Snapshot"
      style = U::Style.new(layout: L::Style.new(direction: :row, align: :center, height: 24,
        min_width: 0, padding: 3, padding_left: compact ? 1 : 7, padding_right: compact ? 1 : 8, gap: 7), clip: true)
      badge = item.target ? U::Widgets.button(style: style) : U::Widgets.panel(style)
      icon = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: 13, height: 13, shrink: 0)))
      icon << U::Icon.new(PAPERCLIP, :primary)
      badge << icon
      unless compact
        badge << U::BoxStyle.new(fill: :surface, radius: 6_f32, border: U::Border.new(1_f32, :border))
        display = badge_caption(title, id == "draft-attachment")
        caption = label(display, :foreground, 12_f32)
        caption.delete(U::Semantics)
        caption << U::Style.new(layout: L::Style.new(min_width: 0, height: 17), clip: true)
        badge << caption
      end
      badge << U::Semantics.new(item.target ? U::Role::Button : U::Role::Status, "Attached #{title}", test_id: "agent:#{id}")
      if item.target
        badge << U::CursorHint.new(:hand)
        badge << Editor::FieldDoc.new(title) if compact || display != title
        badge[U::Interactive].state.on(:click) { |event| event.defer { links.open("##{item.number}") } }
      end
      badge
    end
  end
end
