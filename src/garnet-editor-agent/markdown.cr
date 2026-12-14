require "./widgets"
require "./files"
require "./markdown_inline"

module Garnet::Editor::Agent
  # A reply is a sequence of ordinary Workshop controls. A partial paragraph
  # can become a table or a heading when the next ACP chunk arrives. Reparse
  # the block structure, retaining the matching prefix and its layout caches.
  class Markdown
    include Widgets
    alias T = Garnet::Text
    alias Node = TreeSitter::Node
    getter entity : Entity

    private record Block, kind : String, source : String, entity : Entity, cost : Int32

    private class BudgetExceeded < Exception
    end

    # Keep room for all Replay::LIMIT messages, other docks and the composer
    # under Root's hierarchy limits. Excess content still renders as text.
    private MAX_COST  = 360
    private MAX_DEPTH =   9
    @parser = TreeSitter::Parser.new(TreeSitter::Language.markdown)
    @rendered = [] of Block
    @inline : MarkdownInline
    @font : T::FontFamily
    @source = ""
    @raw : String?
    @budget = MAX_COST

    def initialize(@workspace : Workspace, *, @live = false)
      @font = @workspace.mode_context.font
      @inline = MarkdownInline.new(@workspace.view.theme.color(:primary))
      @entity = group(9)
    end

    def update(raw : String) : Nil
      return if raw == @raw
      @raw = raw
      @entity << U::Semantics.new(:status, raw, test_id: "agent:reply") if @live
      @source = raw.gsub("\r\n", "\n").gsub('\r', '\n').gsub(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x{9f}]/, '�')
      nodes = [] of Node
      refs = {} of String => String
      collect(@parser.parse(@source).root_node, nodes, refs)
      trim(0) unless @inline.references == refs
      @inline.references = refs
      @budget = MAX_COST
      nodes.each_with_index do |node, index|
        mount(node, index)
      rescue BudgetExceeded
        trim(index)
        tail = @source.byte_slice(node.start_byte, @source.bytesize - node.start_byte)
        append("remaining", tail, paragraph(tail), 0)
        return
      end
      trim(nodes.size)
    rescue TreeSitter::Error
      trim(0)
      append("literal", raw, paragraph(raw), 0)
    end

    private def collect(node, nodes, refs) : Nil
      case node.type
      when "section", "document"
        node.each_named_child { |child| collect(child, nodes, refs) }
      when "link_reference_definition"
        label = child_of(node, "link_label").try(&.slice(@source))
        dest = child_of(node, "link_destination").try(&.slice(@source))
        refs[label[1...-1].downcase] ||= dest.lchop('<').rchop('>') if label && dest
      when "block_continuation"
      else
        nodes << node
      end
    end

    private def mount(node, index) : Nil
      source = node.slice(@source)
      kind = node.type
      if (previous = @rendered[index]?) && previous.kind == kind && previous.source == source
        spend(previous.cost)
        return
      end
      trim(index)
      before = @budget
      item = block(node, 0)
      append(kind, source, item, before - @budget)
    end

    private def append(kind, source, item, cost) : Nil
      @entity << item
      @rendered << Block.new(kind, source, item, cost)
    end

    private def trim(size : Int32) : Nil
      while @rendered.size > size
        @rendered.pop.entity.kill!
      end
    end

    private def spend(amount = 1) : Nil
      @budget -= amount
      raise BudgetExceeded.new if @budget < 0
    end

    private def group(gap = 5) : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: gap, min_width: 0, shrink: 0)))
    end

    private def child_of(node : Node, kind : String) : Node?
      node.each_named_child { |child| return child if child.type == kind }
      nil
    end

    # Quote and list prefixes inside multiline nodes are block syntax, not
    # part of the inline text or the language passed to the highlighter.
    private def content(node : Node) : String
      return node.slice(@source) if node.named_child_count == 0
      String.build do |io|
        start = node.start_byte
        node.each_named_child do |child|
          next unless child.type == "block_continuation"
          io << @source.byte_slice(start, child.start_byte - start)
          start = child.end_byte
        end
        io << @source.byte_slice(start, node.end_byte - start)
      end
    end

    private def block(node : Node, depth : Int32) : Entity
      spend(2)
      raise BudgetExceeded.new if depth > MAX_DEPTH
      case node.type
      when "paragraph"
        prose(content(child_of(node, "inline") || node))
      when "atx_heading", "setext_heading"
        heading(node)
      when "fenced_code_block", "indented_code_block"
        code(node)
      when "pipe_table"
        table(node)
      when "block_quote", "section", "list", "list_item"
        container(node, depth)
      when "thematic_break"
        rule = U::Widgets.panel(U::Style.new(layout: L::Style.new(height: 1, shrink: 0)))
        rule << U::BoxStyle.new(fill: :border)
        rule << U::Semantics.new(:separator)
        rule
      else
        paragraph(content(node).rstrip)
      end
    end

    private def prose(text, size = 14_f32, *, bold = false) : Entity
      # Large unformatted tool results use the bounded paragraph renderer.
      if text.bytesize > 8192
        spend(text.bytesize // 1024)
        return paragraph(text, size: size)
      end
      spans = @inline.parse(text, bold: bold)
      caption(U::RichLabel.new(spans, @font, size, @workspace.view.theme.color(:foreground), wrap_long_words: true))
    end

    private def caption(label : U::RichLabel) : Entity
      holder = row
      style = U::Style.new(layout: L::Style.new(grow: 1, basis: 0, min_width: 0), clip: true)
      if label.spans.any?(&.style.link)
        holder << U::Widgets.rich_text(label, style) { |target| open_source(target) }
      else
        holder << U::Widgets.rich_text(label, style)
      end
      holder
    end

    # A click can navigate to a local Crystal citation. Never dispatch a
    # provider-supplied URL to the system or grant the agent a file read.
    private def open_source(target : String) : Nil
      return if target.includes?("://") || target.tr("\\", "/").starts_with?("//")
      return unless match = target.match(/\A([^?#]+\.cr)(?:(?:#L|:)([1-9][0-9]{0,8})(?:-L[1-9][0-9]{0,8})?)?\z/)
      name = match[1]
      return unless root = @workspace.mode_context.project_root
      files = Files.new(root)
      unless File.file?(files.path(name))
        return unless shard = engine_source(name)
        files = shard
      end
      # Validate size and UTF-8 with a separate Files instance, keeping the
      # session's read-before-write stamps independent of UI navigation.
      files.read(name)
      @workspace.open_source(files.path(name), match[2]?.try(&.to_i))
    rescue ArgumentError | File::Error
      # A replayed source may have moved or no longer be accessible.
    end

    private def engine_source(name : String) : Files?
      return unless match = name.match(/\A([a-z0-9][a-z0-9-]*)\/src\//)
      return unless root = Profiler::SpanSources.engine_root
      engine = Files.new(root)
      manifest = engine.path("#{match[1]}/shard.yml")
      return unless File.file?(manifest) && File.open(manifest, &.gets) == "name: garnet-#{match[1]}"
      engine
    end

    private def heading(node) : Entity
      if node.type == "atx_heading"
        level = node.named_child(0).try(&.slice(@source).size) || 1
        text = child_of(node, "inline").try { |part| content(part) } || ""
        text = text.sub(/[ \t]+#+[ \t]*$/, "")
      else
        level = child_of(node, "setext_h1_underline") ? 1 : 2
        body = child_of(node, "paragraph")
        text = body.try { |part| content(child_of(part, "inline") || part) } || ""
      end
      size = {21_f32, 18_f32, 16_f32, 15_f32, 14_f32, 14_f32}[level.clamp(1, 6) - 1]
      prose(text, size, bold: true)
    end

    private def container(node, depth) : Entity
      body = group
      marker = nil.as(String?)
      node.each_named_child do |child|
        case child.type
        when "block_quote_marker", "block_continuation"
          next
        when "list_marker_dot", "list_marker_parenthesis"
          marker = child.slice(@source).strip
        when "list_marker_minus", "list_marker_star", "list_marker_plus"
          marker = "•"
        when "task_list_marker_checked"   then marker = "☑"
        when "task_list_marker_unchecked" then marker = "☐"
        else
          body << block(child, depth + 1)
        end
      end
      if marker
        spend
        line = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, gap: 5, min_width: 0, shrink: 0)))
        line << label(marker, :primary, 13_f32)
        body << U::Style.new(layout: L::Style.new(gap: 5, min_width: 0, grow: 1, basis: 0))
        line << body
        line
      else
        if node.type == "block_quote"
          body << U::Style.new(layout: L::Style.new(gap: 5, min_width: 0, shrink: 0, padding_left: 11))
          body << U::BoxStyle.new(left: U::Border.new(3_f32, :primary))
        end
        body
      end
    end

    private def code(node) : Entity
      if node.type == "indented_code_block"
        text = content(node).gsub(/^(?:    |\t)/m, "").rchop('\n')
      else
        language = child_of(node, "info_string").try(&.slice(@source).split.first?)
        text = child_of(node, "code_fence_content").try { |part| content(part).rchop('\n') } || ""
      end
      theme = @workspace.code_pane.editor.theme
      box = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 9, shrink: 0, min_width: 0), clip: true))
      box << U::BoxStyle.new(fill: theme.background, radius: 5_f32, border: U::Border.new(1_f32, :border))
      spend
      box << caption(@workspace.code_pane.snippet(text, language).with_word_breaks)
      box
    end
  end
end

require "./markdown_table"
