require "acp"
require "uri"

module Garnet::Editor::Agent
  record Message, prompt : String, reply : String, attachment : String? = nil do
    RESOURCE_PREFIX = "garnet://workshop/"

    PLAN     = "Plan is read-only. Inspect and propose changes only. Do not execute commands or make changes."
    WRITE    = "Use the provided client tools for changes and commands. Read targets first. Never bypass client permissions."
    TOOLS    = " Prefer Garnet tools for live project files, scene and diagnostics. Open buffers are unsaved drafts. Bash sees saved files."
    PROFILER = " For profiler questions, start with the attached span or call get_profile_span_source with no arguments for the visible selection. " \
               "Pass a recorded name for other spans. Check the timeline and call tree for measured costs. Cite file and line, distinguish possible code paths from measurements, and flag ambiguous matches."

    def self.policy(plan : Bool, workshop : Bool) : String
      prompt = plan ? PLAN : WRITE
      workshop ? prompt + TOOLS : prompt
    end
  end

  # session/load streams history before it returns. Only collect the text
  # of the last turns. Historical tool calls and approvals are never live.
  class Replay
    LIMIT = 12

    private TEXT_LIMIT = 65_536
    # A provider can concatenate the resource, file links and the question.
    # Keep room for both 64 KiB blocks until we can remove the envelope.
    private TURN_LIMIT = 2 * TEXT_LIMIT + 16_384

    @messages = Deque(Message).new
    @prompt = IO::Memory.new
    @reply = IO::Memory.new
    @text_attachment : String?
    @resource_end : Int32?
    @attachment : String?

    def receive(data : ACP::Protocol::SessionUpdateData) : Nil
      content = data.content || return
      case data.session_update
      when "user_message_chunk"
        flush if @reply.size > 0
        case content.type
        when "resource"
          uri = content.json_unmapped["resource"]?.try(&.as_h?).try(&.["uri"]?).try(&.as_s?)
          @attachment = resource_name(uri) if uri && uri.starts_with?(Message::RESOURCE_PREFIX)
        when "resource_link"
          @attachment ||= content.json_unmapped["name"]?.try(&.as_s?)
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
      text.lchop(prefix).lchop(Message::TOOLS).lchop(Message::PROFILER)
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

    private def resource_name(uri : String) : String
      URI.decode(uri.lchop(Message::RESOURCE_PREFIX)).scrub
    end

    # Codex converts a resource to a URI followed by a context element.
    # Accept only a leading Workshop envelope that repeats the exact URI.
    # Ordinary pasted XML, Markdown links and assistant replies stay literal.
    private ENVELOPE = /\A(garnet:\/\/workshop\/[^\s"<>]+)\r?\n<context ref="\1">\r?\n/

    private def envelope(text : String) : Regex::MatchData?
      candidate = text.lstrip
      # One or more resource links can precede the embedded snapshot.
      # The adapter leaves punctuation in file names unescaped.
      if candidate.starts_with?("[@")
        links, uri, rest = candidate.partition(Message::RESOURCE_PREFIX)
        return unless links.includes?("](file://") && links.rstrip.ends_with?(')')
        candidate = uri + rest
      end
      ENVELOPE.match(candidate)
    end

    private def unpack(raw : String) : String
      prompt = without_policy(raw)
      if header = envelope(prompt)
        @attachment = resource_name(header[1])
        if boundary = @resource_end
          return raw.byte_slice(boundary, raw.bytesize - boundary)
        end
        # The snapshot can itself contain a closing tag. An interrupted
        # replay without the final delimiter must not expose the payload.
        _, delimiter, question = prompt.rpartition("\n</context>")
        return delimiter.empty? ? "" : question
      end
      if context = @text_attachment
        return context if prompt.empty?
        @attachment = context.partition('\n').first.lchop("Attached ")
      end
      prompt
    end

    private def flush
      return if @prompt.size == 0 && @reply.size == 0 && !@attachment
      @messages.shift if @messages.size >= LIMIT
      prompt = unpack(@prompt.to_s)
      @messages << Message.new(bounded(prompt), @reply.to_s, @attachment.try(&.[0, 1024]))
      @attachment = @text_attachment = @resource_end = nil
      @prompt.clear
      @reply.clear
    end
  end
end
