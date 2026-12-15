require "./files"
require "./replay"
require "garnet-scene-data/editor/workspace"

module Garnet::Editor::Agent
  # Per-turn references are immutable. Opening a link is a local user action,
  # with an independent Files instance so no tool gains a read stamp.
  class Links
    private CODE  = "garnet://code/"
    private LINES = /\AL([1-9][0-9]{0,8})(?:-L?([1-9][0-9]{0,8}))?\z/
    private BYTES = /\AB([0-9]{1,9})-([0-9]{1,9})-([0-9a-f]{64})\z/

    def initialize(@workspace : Workspace, @references = [] of AttachmentLink, @on_result : Proc(Bool, Nil)? = nil)
    end

    def open(target : String) : Nil
      return unless target.starts_with?("garnet://") || target.matches?(/\A#[1-9][0-9]{0,7}\z/) || source?(target)
      result = resolve(target)
      @on_result.try &.call(result)
    end

    private def resolve(target : String) : Bool
      if target.starts_with?('#')
        number = target.lchop('#').to_i
        item = @references.find(&.number.==(number)) || return false
        target = item.target || return false
      end
      if target.starts_with?(CODE)
        open_source(target.lchop(CODE), project_only: true, excerpt: item.try(&.excerpt))
      elsif target.starts_with?("garnet://")
        @workspace.reveal_reference(target)
      else
        open_source(target, project_only: false)
      end
    rescue ArgumentError | IO::Error
      false
    end

    private def source?(target)
      !target.includes?("://") && target.matches?(/\A[^?#]+\.cr(?:(?:#L|:)[1-9][0-9]{0,8}(?:-L?[1-9][0-9]{0,8})?)?\z/)
    end

    private def open_source(target, *, project_only, excerpt = nil) : Bool
      return false if target.bytesize > 4096 || target.matches?(/%(?![0-9a-fA-F]{2})/)
      raw, _, anchor = target.sub(/\.cr:(\d+(?:-L?\d+)?)\z/, ".cr#L\\1").partition('#')
      name = URI.decode(raw)
      return false unless safe_name?(name, project_only)
      root = @workspace.mode_context.project_root || return false
      files = Files.new(root, @workspace.code_pane)
      unless File.file?(files.path(name))
        return false if project_only
        files = engine_source(name) || return false
      end
      path = files.path(name)
      return false unless Garnet::CodeEditor::FileKind.classify(path).text?
      text = files.read(name)
      if excerpt
        first = text.byte_index(excerpt) || return false
        return false if text.byte_index(excerpt, first + 1)
        return select_range(path, first, first + excerpt.bytesize)
      end
      navigate(path, text, anchor)
    end

    private def safe_name?(name, project_only)
      return false if !name.valid_encoding? || name.tr("\\", "/").starts_with?("//")
      !project_only || !(name.starts_with?('/') || name.includes?('\\') || name.includes?(':'))
    end

    private def navigate(path, text, anchor)
      return @workspace.open_source(path) if anchor.empty?
      if lines = LINES.match(anchor)
        select_lines(path, text, lines)
      elsif bytes = BYTES.match(anchor)
        select_bytes(path, text, bytes)
      else
        false
      end
    end

    private def select_lines(path, text, lines)
      first = lines[1].to_i
      last = lines[2]?.try(&.to_i) || first
      return false unless first <= last && last <= text.count('\n') + 1
      return false unless @workspace.open_source(path, first)
      buffer = @workspace.code_pane.active_buffer || return false
      highlight(buffer, buffer.line_start(first - 1), buffer.line_end(last - 1))
    end

    private def select_bytes(path, text, bytes)
      first, last = bytes[1].to_i, bytes[2].to_i
      return false unless first < last && last <= text.bytesize
      value = text.byte_slice(first, last - first)
      return false unless value.valid_encoding? && Digest::SHA256.hexdigest(value) == bytes[3]
      select_range(path, first, last)
    end

    private def select_range(path, first, last)
      return false unless @workspace.open_source(path)
      buffer = @workspace.code_pane.active_buffer || return false
      highlight(buffer, first, last)
    end

    private def highlight(buffer, first, last)
      buffer.select(last, first)
      @workspace.code_pane.editor.ensure_cursor_visible
      @workspace.code_pane.editor.sync_status
      true
    end

    private def engine_source(name : String) : Files?
      return unless match = name.match(/\A([a-z0-9][a-z0-9-]*)\/src\//)
      return unless root = Profiler::SpanSources.engine_root
      engine = Files.new(root, @workspace.code_pane)
      manifest = engine.path("#{match[1]}/shard.yml")
      return unless File.file?(manifest) && File.open(manifest, &.gets) == "name: garnet-#{match[1]}"
      engine
    end
  end
end
