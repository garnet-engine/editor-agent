module Garnet::Editor::Agent
  class Markdown
    private alias CellRow = Array(U::RichLabel)

    private def table(node : Node) : Entity
      header = child_of(node, "pipe_table_header") || return paragraph(node.slice(@source))
      delimiter = child_of(node, "pipe_table_delimiter_row") || return paragraph(node.slice(@source))
      names = cells(header)
      return paragraph(node.slice(@source)) if names.empty?
      alignments = cells(delimiter).map { |cell| alignment(cell) }
      spend(names.size)
      columns = names.map_with_index do |name, index|
        title = cell_label(name, alignments[index]?, heading: true)
        U::TableColumn(CellRow).rich(title) { |row| row[index] }
      end
      rows = [] of CellRow
      node.each_named_child do |child|
        next unless child.type == "pipe_table_row"
        spend(names.size + 1)
        values = cells(child)
        rows << CellRow.new(names.size) { |index| cell_label(values[index]? || "", alignments[index]?) }
      end
      U::Widgets.data_table(rows, columns, @font, on_link: ->(target : String) { @links.open(target) })
    end

    # The block grammar can omit empty interior cells. Split only recognized
    # table rows, counting escaped pipes as part of their original column.
    private def cells(node : Node) : Array(String)
      line = node.slice(@source).strip.lchop('|')
      result = [] of String
      start = 0
      escaped = false
      line.to_slice.each_with_index do |byte, index|
        if byte == '|'.ord && !escaped
          result << line.byte_slice(start, index - start).strip
          start = index + 1
        end
        escaped = !escaped && byte == '\\'.ord
      end
      result << line.byte_slice(start, line.bytesize - start).strip if start < line.bytesize
      result
    end

    private def alignment(cell) : T::TextAlign
      return T::TextAlign::Start unless cell.ends_with?(':')
      cell.starts_with?(':') ? T::TextAlign::Center : T::TextAlign::End
    end

    private def cell_label(text, alignment, *, heading = false) : U::RichLabel
      spans = @inline.parse(text.gsub("\\|", "|"), bold: heading)
      U::RichLabel.new(spans, @font, 13, @workspace.view.theme.color(:foreground), align: alignment || T::TextAlign::Start, wrap_long_words: true)
    end
  end
end
