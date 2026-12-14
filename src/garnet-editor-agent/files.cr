require "garnet-code-editor"
require "garnet-scene-data/editor/file_commit"
require "./permissions"

module Garnet::Editor::Agent
  # Editor text and disk state are both part of the revision under review.
  # A tab closing (or reopening with identical text) invalidates the edit.
  class Files
    MAX_BYTES   = 1_048_576
    MAX_RESULTS =       150
    alias Buffer = Garnet::CodeEditor::CodeBuffer

    record Stamp, hash : String?, buffer_id : UInt64?, revision : UInt64?
    record Snapshot, path : String, text : String, buffer : Buffer?, stamp : Stamp
    record Change, before : Snapshot, content : String, action : Action

    getter root : String
    @project : String
    @read = {} of String => Stamp

    def initialize(project : String, @pane : Garnet::CodeEditor::CodePane? = nil,
                   @drafts = {} of String => String)
      @project = File.expand_path(project)
      @root = File.realpath(@project)
    end

    # Copy only immutable text references before submitting a scan to
    # Workshop's worker pool. Never read the live UI from a job thread.
    def for_scan : self
      drafts = {} of String => String
      @pane.try &.buffers.each do |buffer|
        next unless file = buffer.path
        drafts[path(file)] = buffer.text
      rescue ArgumentError | File::Error
        next
      end
      Files.new(@project, drafts: drafts)
    end

    # Work only in the project. Reject hidden metadata (including the
    # editor's full MCP credentials) and links even in an intermediate path.
    def path(input : String) : String
      relative = project_path(input)
      return @root if relative.to_s == "."
      validated_path(relative)
    end

    # A selected profile is a link, never a general file-tool capability.
    # The editor normally stores recordings in .garnet/profiles.
    def attachment_path(input : String, open_profile : String?) : String
      relative = project_path(input)
      # Workshop can open a project through an alias. Compare both names
      # relative to that project before validating each path component.
      recording = open_profile && input.ends_with?(".gprof") && relative == project_path(open_profile)
      full = validated_path(relative, recording: !!recording)
      raise ArgumentError.new("The attached file no longer exists.") unless File.file?(full)
      full
    end

    private def project_path(input : String) : Path
      raise ArgumentError.new("Invalid project path") if input.empty? || input.matches?(/[\x00-\x1f]/)
      raise ArgumentError.new("Parent paths are not allowed") if input.tr("\\", "/").split('/').includes?("..")
      absolute = Path[input].expand(@root)
      relative = ProjectPaths.relative?(absolute, Path[@root]) || ProjectPaths.relative?(absolute, Path[@project])
      raise ArgumentError.new("Path outside the project") unless relative
      relative
    end

    private def validated_path(relative : Path, *, recording = false) : String
      current = @root
      relative.each_part do |part|
        recording_dir = recording && current == @root && part == ".garnet"
        if (part.starts_with?('.') && !recording_dir) || part.includes?(':') || part.ends_with?(' ') || part.ends_with?('.')
          raise ArgumentError.new("Hidden or invalid project path")
        end
        current = File.join(current, part)
        if info = File.info?(current, false)
          raise ArgumentError.new("Unsupported file or symlink") unless info.file? || info.directory?
          raise ArgumentError.new("Symlinks are not allowed") if info.symlink?
        end
      end
      current
    end

    def relative(filename : String) : String
      Path[filename].relative_to(@root).to_posix.to_s
    end

    def directory(input : String) : String
      full = path(input)
      raise ArgumentError.new("Directory not found") unless Dir.exists?(full)
      full
    end

    def read(input : String, line : Int32? = nil, limit : Int32? = nil) : String
      raise ArgumentError.new("Lines and limits start at one") if (line && line < 1) || (limit && limit < 1)
      source = snapshot(input)
      @read[source.path] = source.stamp
      return source.text unless line || limit
      lines = source.text.lines
      start = (line || 1) - 1
      return "" if start >= lines.size
      lines[start, {limit || lines.size, lines.size - start}.min].join('\n')
    end

    def write(input : String, content : String) : Change
      propose(snapshot(input, allow_new: true), content)
    end

    def edit(input : String, old : String, replacement : String) : Change
      source = snapshot(input)
      if old.empty? || !(first = source.text.index(old)) || source.text.index(old, first + 1)
        raise ArgumentError.new("The old text must match exactly once")
      end
      propose(source, source.text.sub(old) { replacement })
    end

    def apply(change : Change) : String
      original = change.before
      current = snapshot(original.path, allow_new: true)
      raise ArgumentError.new("File changed during review. Read it again.") unless current.stamp == original.stamp
      if (buf = original.buffer) && (pane = @pane)
        unless pane.replace_contents(buf, buf.revision, change.content)
          raise ArgumentError.new("Draft changed during review. Read it again.")
        end
        result = "Updated open draft. Save in Code to write to disk."
      else
        publish(original.path, change.content)
        result = "Wrote #{relative(original.path)} to disk."
      end
      @read[original.path] = snapshot(original.path).stamp
      result
    end

    def list(under : String = ".", glob : String = "*", check : Proc(Nil)? = nil) : String
      found = [] of String
      walk(under, check) do |file|
        name = relative(file)
        if matches?(glob, name)
          found << name
          break if found.size >= MAX_RESULTS
        end
      end
      found.join('\n')
    end

    def search(query : String, under : String = ".", glob : String = "*", check : Proc(Nil)? = nil) : String
      raise ArgumentError.new("Provide literal search text") if query.empty?
      matches = [] of String
      remaining = 8 * MAX_BYTES
      walk(under, check) do |file|
        name = relative(file)
        next unless matches?(glob, name)
        break if remaining <= 0
        begin
          path(file)
          draft = @drafts[file]? || buffer_for(file).try(&.text)
          size = draft.try(&.bytesize) || File.size(file)
          next if size > MAX_BYTES
          break if size > remaining
          remaining -= size
          text = check_text(draft || File.read(file))
        rescue ArgumentError | File::Error
          next
        end
        add_matches(matches, text, name, query)
        break if matches.size >= MAX_RESULTS
      end
      matches.join('\n')
    end

    private def add_matches(matches : Array(String), text : String, name : String, query : String) : Nil
      text.each_line.with_index(1) do |line, number|
        next unless line.includes?(query)
        matches << "#{name}:#{number}: #{line[0, 300]}"
        break if matches.size >= MAX_RESULTS
      end
    end

    private def matches?(glob : String, name : String) : Bool
      File.match?(glob, name) || File.match?(glob, File.basename(name))
    end

    private def walk(under : String, check : Proc(Nil)?, & : String ->) : Nil
      dirs = Deque(String).new << directory(under)
      count = 0
      while dir = dirs.shift?
        Dir.children(directory(dir)).sort!.each do |entry|
          check.try &.call
          return if (count += 1) > 8000
          next if entry.starts_with?('.') || entry.in?("node_modules", "build", "target", "vendor", "lib")
          full = File.join(dir, entry)
          info = File.info?(full, false)
          next if !info || info.symlink?
          if info.directory?
            dirs << full
          elsif info.file?
            yield full
          end
        end
      end
    end

    private def buffer_for(full : String) : Buffer?
      @pane.try &.buffers.find do |buffer|
        next false unless p = buffer.path
        File.expand_path(p) == full || (File.exists?(p) && File.exists?(full) && File.same?(p, full, true))
      end
    end

    private def snapshot(input : String, *, allow_new = false) : Snapshot
      full = path(input)
      buf = buffer_for(full)
      disk = if info = File.info?(full, false)
               raise ArgumentError.new("Expected a regular text file") unless info.file?
               raise ArgumentError.new("File exceeds 1 MiB") if info.size > MAX_BYTES
               check_text(File.read(full))
             end
      raise ArgumentError.new("File not found") unless disk || buf || allow_new
      text = check_text(buf.try(&.text) || disk || "")
      stamp = Stamp.new(disk.try { |value| Digest::SHA256.hexdigest(value) }, buf.try(&.object_id), buf.try(&.revision))
      Snapshot.new(full, text, buf, stamp)
    end

    private def check_text(text : String) : String
      raise ArgumentError.new("File exceeds 1 MiB") if text.bytesize > MAX_BYTES
      raise ArgumentError.new("Only UTF-8 text files are supported") if text.includes?('\0') || !text.valid_encoding?
      text
    end

    private def propose(source : Snapshot, content : String) : Change
      check_text(content)
      if (stamp = @read[source.path]?) && stamp != source.stamp
        raise ArgumentError.new("File changed since last read. Read it again.")
      end
      name = relative(source.path)
      where = source.buffer ? "open draft" : "disk"
      title = source.buffer ? "Edit open draft" : "Write to disk"
      action = Action.new(title, "#{name}\n#{Files.diff(source.text, content)}", source.path, "This file (#{where})")
      Change.new(source, content, action)
    end

    # A single hunk keeps the full changed range including blank lines.
    def self.diff(before : String, after : String) : String
      a = before.split('\n')
      b = after.split('\n')
      skip = 0
      while skip < a.size && skip < b.size && a[skip] == b[skip]
        skip += 1
      end
      while a.size > skip && b.size > skip && a.last == b.last
        a.pop
        b.pop
      end
      String.build do |io|
        io << "@@ line #{skip + 1} @@\n"
        a.each.skip(skip).each { |line| io << '-' << line << '\n' }
        b.each.skip(skip).each { |line| io << '+' << line << '\n' }
      end
    end

    private def publish(full : String, content : String) : Nil
      dir = File.dirname(full)
      Dir.mkdir_p(dir)
      path(full)
      permissions = File.info?(full).try(&.permissions)
      transaction = Garnet::Editor::FileCommit.new
      begin
        transaction.write(full) do |io|
          io.as(File).chmod(permissions) if permissions
          io << content
        end
        transaction.commit
      ensure
        transaction.discard
      end
    end
  end
end
