require "acp"

module Garnet::Editor::Agent
  record Message, prompt : String, reply : String, attachment : String? = nil do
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
    @messages = Deque(Message).new
    @prompt = IO::Memory.new
    @reply = IO::Memory.new
    @after_policy = false
    @context : String?

    def receive(data : ACP::Protocol::SessionUpdateData) : Nil
      text = data.content.try(&.text) || return
      case data.session_update
      when "user_message_chunk"
        flush if @reply.size > 0
        user_chunk(text)
      when "agent_message_chunk"
        append(@reply, text)
      end
    end

    # A Workshop turn contains a policy block, an optional text attachment
    # for agents without embedded context support, then the user's message.
    private def user_chunk(text : String) : Nil
      if @prompt.size == 0 && !@after_policy && !@context
        if prefix = {Message::PLAN, Message::WRITE}.find { |value| text.starts_with?(value) }
          text = text.lchop(prefix).lchop(Message::TOOLS).lchop(Message::PROFILER).lstrip
          @after_policy = text.empty?
          return if @after_policy
        end
      end
      if @after_policy
        @after_policy = false
        if text.starts_with?("Attached ") && text.includes?('\n')
          @context = text.byte_slice(0, 65536).scrub("")
          return
        end
      end
      append(@prompt, text)
    end

    def finish : Deque(Message)
      flush
      @messages
    end

    private def append(buffer, text)
      remaining = 65536 - buffer.size
      return if remaining <= 0
      buffer << (text.bytesize <= remaining ? text : text.byte_slice(0, remaining).scrub(""))
    end

    private def flush
      return if @prompt.size == 0 && @reply.size == 0 && !@context
      @messages.shift if @messages.size >= LIMIT
      prompt = @prompt.to_s
      if context = @context
        if prompt.empty?
          prompt = context
        else
          attachment = context.partition('\n').first.lchop("Attached ")[0, 80]
        end
      end
      @messages << Message.new(prompt, @reply.to_s, attachment)
      @context = nil
      @after_policy = false
      @prompt.clear
      @reply.clear
    end
  end
end
