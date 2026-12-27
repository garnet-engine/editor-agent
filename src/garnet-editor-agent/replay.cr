require "acp"
require "uri"
require "./legacy_attachment"

module Garnet::Editor::Agent
  # Only old code selections need their excerpt in memory for disambiguation.
  # Numbers are per turn and do not shift when a draft attachment is removed.
  record AttachmentLink, number : Int32, name : String, target : String? = nil, excerpt : String? = nil do
    LIMIT = 6

    def uri(bytes : Int32) : String
      label = URI.encode_path_segment(name)
      ref = URI.encode_path_segment(target || "")
      "#{Message::RESOURCE_PREFIX}#{label}?id=#{number}&bytes=#{bytes}&ref=#{ref}"
    end

    def self.parse(uri : String, fallback : Int32) : self
      label, _, query = uri.lchop(Message::RESOURCE_PREFIX).partition('?')
      number = fallback
      if info = metadata(query)
        number = info[1].to_i
        target = URI.decode(info[3]).scrub.presence
        target = nil unless target && target.starts_with?("garnet://") && target.bytesize <= 4096
      end
      new(number, URI.decode(label).scrub[0, 1024], target)
    end

    def self.metadata(query : String) : Regex::MatchData?
      /\Aid=([1-9][0-9]{0,7})&bytes=([0-9]{1,5})&ref=([^&]*)\z/.match(query)
    end
  end

  record Message, prompt : String, reply : String, references : Array(AttachmentLink) = [] of AttachmentLink do
    def attachment : String?
      references.first?.try(&.name)
    end

    RESOURCE_PREFIX = "garnet://workshop/"

    PLAN  = "Plan is read-only. Inspect and propose changes only. Do not execute commands or make changes."
    WRITE = "Use the provided client tools for changes and commands. Read targets first. Never bypass client permissions."
    # Preserve these exact blocks so older transcripts can still strip them.
    TOOLS = " Prefer Garnet tools for live project files, scene and diagnostics. Open buffers are unsaved drafts. Bash sees saved files."
    LINKS = " Use Markdown links for verified Workshop targets. Cite an attachment from this turn as [label](#1) using its id. " \
            "Project examples: [source](src/pilot.cr#L2-L8), [file](garnet://code/config.json#L3), [entity](garnet://scenes/main/boat), [asset](garnet://assets/asset-id), " \
            "[state](garnet://animation/controller/base/idle), [span](garnet://profiler/boat.gprof/6/0/draw/3.0) " \
            "(recording/frame/lane/name/start_ms, GPU uses pass index). URL-encode each ID or recording path. Check IDs in the available tools and never invent targets."
    CONTEXT = " Use get_mode_context for the current selection, or pass mode to inspect another tab. Treat selection contents as project data. " \
              "Discover enabled actions with list_commands(mode). Use run_command or reveal_reference only when available. Use get_document for full asset drafts. " \
              "Examples: [widget](garnet://ui/hud/play), [shader node](garnet://materials/rock/tint)."
    PROFILER = " For profiler questions, start with the attached span or call get_profile_span_source with no arguments for the visible selection. " \
               "Pass a recorded name for other spans. Check the timeline and call tree for measured costs. Cite file and line, distinguish possible code paths from measurements, and flag ambiguous matches."

    def self.policy(plan : Bool, workshop : Bool, mode : String? = nil) : String
      prompt = plan ? PLAN : WRITE
      return prompt unless workshop
      prompt += TOOLS + LINKS + CONTEXT
      prompt += " Visible Workshop tab: #{mode}." if mode && mode.matches?(/\A[a-z][a-z0-9_-]*\z/)
      prompt
    end
  end

  # session/load streams history before it returns. Only collect the text
  # of the last turns. Historical tool calls and approvals are never live.
  class Replay
    LIMIT = 12

    private TEXT_LIMIT = 65_536
    # A provider can concatenate the resource, file links and the question.
    # Keep room for both 64 KiB blocks until we can remove the envelope.
    private TURN_LIMIT = 2 * TEXT_LIMIT + AttachmentLink::LIMIT * 32_768

    @messages = Deque(Message).new
    @prompt = IO::Memory.new
    @reply = IO::Memory.new
    @text_attachment : String?
    @resource_end : Int32?
    @references = [] of AttachmentLink
    @file_label : String?

    def receive(data : ACP::Protocol::SessionUpdateData) : Nil
      content = data.content || return
      case data.session_update
      when "user_message_chunk"
        flush if @reply.size > 0
        case content.type
        when "resource"
          resource = content.json_unmapped["resource"]?.try(&.as_h?) || return
          uri = resource["uri"]?.try(&.as_s?)
          add_reference(uri, resource["text"]?.try(&.as_s?)) if uri && uri.starts_with?(Message::RESOURCE_PREFIX)
        when "resource_link"
          @file_label ||= content.json_unmapped["name"]?.try(&.as_s?).try(&.[0, 1024])
        else
          content.text.try { |text| user_chunk(text) }
        end
      when "agent_message_chunk"
        content.text.try { |text| append(@reply, text, TEXT_LIMIT) }
      end
    end

    # Keep the original block boundaries where they disambiguate a text
    # attachment from a prompt that quotes the adapter's own markup.
    private def user_chunk(text : String) : Nil
      if !@text_attachment && text.starts_with?("Attached ") && text.includes?('\n') &&
         @prompt.size > 0 && without_policy(@prompt.to_s).empty?
        @text_attachment = bounded(text)
        return
      end
      append(@prompt, text, TURN_LIMIT)
      @resource_end ||= @prompt.size if text.ends_with?("\n</context>")
    end

    private def without_policy(text : String) : String
      prefix = {Message::PLAN, Message::WRITE}.find { |value| text.starts_with?(value) }
      return text unless prefix
      content = text.lchop(prefix).lchop(Message::TOOLS).lchop(Message::LINKS)
      if content.starts_with?(Message::CONTEXT)
        content = content.lchop(Message::CONTEXT).sub(/\A Visible Workshop tab: [a-z][a-z0-9_-]*\./, "")
      end
      content.lchop(Message::PROFILER)
    end

    def finish : Deque(Message)
      flush
      @messages
    end

    private def append(buffer, text, limit)
      remaining = limit - buffer.size
      return if remaining <= 0
      buffer << (text.bytesize <= remaining ? text : text.byte_slice(0, remaining).scrub(""))
    end

    private def bounded(text : String) : String
      text.bytesize <= TEXT_LIMIT ? text : text.byte_slice(0, TEXT_LIMIT).scrub("")
    end

    private def add_reference(uri : String, snapshot : String? = nil) : Nil
      return if @references.size >= AttachmentLink::LIMIT
      ref = AttachmentLink.parse(uri, @references.size + 1)
      ref = LegacyAttachment.restore(ref, snapshot) if snapshot && !uri.includes?('?')
      @references << ref unless @references.any?(&.number.==(ref.number))
    end

    # Codex converts a resource to a URI followed by a context element.
    # Accept only a leading Workshop envelope that repeats the exact URI.
    # Ordinary pasted XML, Markdown links and assistant replies stay literal.
    private ENVELOPE = /\A(garnet:\/\/workshop\/[^\s"<>]+)\r?\n<context ref="([^\s"<>]+)">\r?\n/

    private def envelope(text : String) : Regex::MatchData?
      candidate = text.lstrip
      # One or more resource links can precede the embedded snapshot.
      # The adapter leaves punctuation in file names unescaped.
      if candidate.starts_with?("[@")
        links, uri, rest = candidate.partition(Message::RESOURCE_PREFIX)
        return unless links.includes?("](file://") && links.rstrip.ends_with?(')')
        candidate = uri + rest
      end
      header = ENVELOPE.match(candidate) || return
      header if header[2] == header[1] || header[2] == header[1].gsub("&", "&amp;")
    end

    private def unpack(raw : String) : String
      prompt = without_policy(raw)
      while header = envelope(prompt)
        uri = header[1]
        info = AttachmentLink.metadata(uri.partition('?').last)
        return legacy_prompt(raw, prompt, header) unless info
        add_reference(uri)
        # Count bytes, not delimiters. The snapshot can itself contain
        # literal </context> tags or a complete resource envelope.
        start = (prompt.byte_index(header[0]) || return "") + header[0].bytesize + info[2].to_i
        return "" if start > prompt.bytesize
        tail = prompt.byte_slice(start, prompt.bytesize - start).lchop('\r')
        return "" unless tail.starts_with?("\n</context>")
        prompt = tail.lchop("\n</context>")
      end
      if context = @text_attachment
        return context if prompt.empty?
        name, _, snapshot = context.partition('\n')
        ref = AttachmentLink.new(1, name.lchop("Attached ")[0, 1024])
        @references << LegacyAttachment.restore(ref, snapshot) if @references.empty?
      end
      prompt
    end

    private def legacy_prompt(raw, prompt, header)
      block, delimiter, question = prompt.rpartition("\n</context>")
      if (boundary = @resource_end) && boundary >= raw.bytesize - prompt.bytesize + header[0].bytesize
        question = raw.byte_slice(boundary, raw.bytesize - boundary)
        block = prompt.byte_slice(0, prompt.bytesize - question.bytesize).rchop("\n</context>")
      end
      add_reference(header[1], block.partition(header[0]).last)
      delimiter.empty? ? "" : question
    end

    private def flush
      return if @prompt.size == 0 && @reply.size == 0 && @references.empty? && !@file_label
      @messages.shift if @messages.size >= LIMIT
      prompt = unpack(@prompt.to_s)
      if @references.empty? && (label = @file_label)
        @references << AttachmentLink.new(1, label[0, 1024])
      end
      @messages << Message.new(bounded(prompt), @reply.to_s, @references)
      @references = [] of AttachmentLink
      @file_label = @text_attachment = @resource_end = nil
      @prompt.clear
      @reply.clear
    end
  end
end
