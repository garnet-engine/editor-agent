require "html"
require "tree-sitter"
require "garnet-ui"

module Garnet::Editor::Agent
  # Tree-sitter leaves ordinary text in the byte gaps between named nodes.
  # Preserve those gaps and apply nested styles only to their own contents.
  class MarkdownInline
    alias T = Garnet::Text
    alias Node = TreeSitter::Node
    @parser = TreeSitter::Parser.new(TreeSitter::Language.markdown_inline)
    @source = ""
    @spans = [] of T::RichSpan
    property references = {} of String => String

    def initialize(@accent : Garnet::Color)
    end

    def parse(text : String, *, bold = false) : Array(T::RichSpan)
      @source = text
      @spans = [] of T::RichSpan
      style = T::SpanStyle.new(bold: bold)
      children(@parser.parse(text).root_node, style, 0)
      @spans
    end

    # Preserve the user's literal code, whitespace and line breaks. Only
    # top-level Markdown links in the prompt become interactive spans.
    def prompt(text : String) : Array(T::RichSpan)
      @source = text
      @spans = [] of T::RichSpan
      style = T::SpanStyle.new
      cursor = 0
      @parser.parse(text).root_node.each_named_child do |node|
        next unless node.type == "inline_link"
        write(text.byte_slice(cursor, node.start_byte - cursor), style)
        link(node, style, 0)
        cursor = node.end_byte
      end
      write(text.byte_slice(cursor, text.bytesize - cursor), style)
      @spans
    rescue TreeSitter::Error
      [T::RichSpan.new(text)]
    end

    private def children(node : Node, style : T::SpanStyle, depth : Int32) : Nil
      return write(node.slice(@source), style) if depth >= 24
      cursor = node.start_byte
      node.each_named_child do |child|
        gap(cursor, child.start_byte, style)
        render(child, style, depth + 1)
        cursor = child.end_byte
      end
      gap(cursor, node.end_byte, style)
    end

    private def gap(first, last, style) : Nil
      return if last <= first
      write(@source.byte_slice(first, last - first).gsub(/[ \t]*\n[ \t]*/, " "), style)
    end

    private def write(text : String, style : T::SpanStyle) : Nil
      return if text.empty?
      @spans << T::RichSpan.new(text.gsub('\t', "    "), style)
    end

    private def render(node, style, depth) : Nil
      case node.type
      when "emphasis_delimiter"
        # Formatting belongs to the enclosing node.
      when "strong_emphasis"
        children(node, style.with(bold: true), depth)
      when "emphasis"
        children(node, style.with(italic: true), depth)
      when "strikethrough"
        children(node, style.with(strikethrough: true), depth)
      when "code_span"
        code(node, style)
      when "inline_link", "image", "full_reference_link", "collapsed_reference_link", "shortcut_link"
        link(node, style, depth)
      else
        literal(node, style)
      end
    end

    private def literal(node, style) : Nil
      text = node.slice(@source)
      case node.type
      when "hard_line_break"
        write("\n", style)
      when "backslash_escape"
        write(text.lchop('\\'), style)
      when "entity_reference", "numeric_character_reference"
        write(HTML.unescape(text).gsub(/[\x00-\x1f\x7f-\x{9f}]/, '�'), style)
      when "uri_autolink", "email_autolink"
        target = text.lchop('<').rchop('>')
        write(target, style.with(link: target, underline: true, color: @accent))
      else
        # Never treat adapter output as UI markup or execute raw HTML.
        write(text, style)
      end
    end

    private def code(node, style) : Nil
      first = node.named_child(0).try(&.end_byte) || node.start_byte
      last = node.named_child(node.named_child_count - 1).try(&.start_byte) || node.end_byte
      text = @source.byte_slice(first, {last - first, 0}.max).gsub('\n', ' ')
      text = text[1...-1] if text.starts_with?(' ') && text.ends_with?(' ') && !text.blank?
      write(text, style.with(color: @accent))
    end

    private def link(node, style, depth) : Nil
      title = nil.as(Node?)
      key = target = nil.as(String?)
      node.each_named_child do |child|
        case child.type
        when "link_text", "image_description" then title = child
        when "link_destination"               then target = child.slice(@source).lchop('<').rchop('>')
        when "link_label"                     then key = child.slice(@source).lchop('[').rchop(']')
        end
      end
      key ||= title.try(&.slice(@source))
      target ||= references[key.downcase]? if key
      if node.type == "image"
        # Images are descriptions only. Rendering never fetches remote data.
        title ? children(title, style.with(italic: true), depth) : write("Image", style)
      elsif target
        linked = style.with(link: target, underline: true, color: @accent)
        title ? children(title, linked, depth) : write(target, linked)
      else
        write(node.slice(@source), style)
      end
    end
  end
end
