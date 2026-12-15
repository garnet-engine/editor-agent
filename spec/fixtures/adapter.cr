require "json"
require "http/client"

# Run the spec binary as a separate stdio agent. Using literal JSON here
# makes the test independent of the client's serialization and defaults.
module AdapterFixture
  def self.reply(id, result) : Nil
    puts({jsonrpc: "2.0", id: id, result: result}.to_json)
    STDOUT.flush
  end

  def self.send_update(update) : Nil
    puts({jsonrpc: "2.0", method: "session/update", params: {sessionId: "first", update: update}}.to_json)
    STDOUT.flush
  end

  def self.mcp(server : JSON::Any, method : String, params)
    return via_stdio(server, method, params) if server["command"]?
    headers = HTTP::Headers{"Content-Type" => "application/json"}
    server["headers"].as_a.each { |header| headers[header["name"].as_s] = header["value"].as_s }
    response = HTTP::Client.post(server["url"].as_s, headers: headers,
      body: {jsonrpc: "2.0", id: 1, method: method, params: params}.to_json)
    JSON.parse(response.body)["result"]
  end

  def self.via_stdio(server, method, params)
    agent_env = server["env"].as_a.to_h { |var| {var["name"].as_s, var["value"].as_s} }
    child = Process.new(server["command"].as_s, server["args"].as_a.map(&.as_s), env: agent_env,
      input: :pipe, output: :pipe)
    child.input.puts({jsonrpc: "2.0", id: 1, method: method, params: params}.to_json)
    child.input.flush
    JSON.parse(child.output.gets || raise("no response from bridge"))["result"]
  ensure
    if child
      # The relay reads until EOF. Recent Crystal versions wait for
      # process exit before closing pipes, so signal EOF explicitly.
      child.input.close
      child.wait
    end
  end

  def self.respond(server, question, mode, count, blocks)
    return blocks.to_json if question == "attachment blocks"
    if question == "cite the first attachment"
      raise "missing link instructions" unless blocks.first["text"].as_s.includes?("[label](#1)")
      raise "missing reference id" unless blocks[1]["resource"]["uri"].as_s.includes?("?id=1&")
      return "\n\n[Original selection](#1)"
    end
    if question == "markdown"
      return "\n\n## Timing\n\n**CPU** and `GPU`\n\n| Pass | Time |\n|---|---:|\n| water | 4 ms |\n\n```crystal\nclass Boat\nend\n```"
    end
    if question == "look up selected span"
      answer = mcp(server, "tools/call", {name: "get_profile_span_source", arguments: {} of String => String})
      return answer["structuredContent"].to_json
    end
    if question == "stream"
      send_update({sessionUpdate: "tool_call", toolCallId: "one", title: "Read pilot.cr", status: "in_progress"})
      return "\t" + "海" * 24000
    end
    if question == "drift"
      send_update({sessionUpdate: "current_mode_update", currentModeId: "unsafe"})
      return "should be ignored"
    end
    if question.in?("edit", "undo edit")
      before, after = question == "edit" ? {"wave", "swell"} : {"swell", "wave"}
      answer = mcp(server, "tools/call", {name: "edit_file", arguments: {path: "pilot.cr", old_text: before, new_text: after}})
      answer["content"][0]["text"].as_s
    else
      names = mcp(server, "tools/list", {} of String => String)["tools"].as_a.map(&.["name"].as_s)
      message = "#{mode}/#{count}: bash=#{names.includes?("bash")}"
      if resource = blocks.find { |block| block["type"] == "resource" }
        message += " #{resource["resource"]["text"]}"
      end
      message
    end
  end

  def self.open_session(msg, kind, id, mode, selected)
    server = msg["params"]["mcpServers"][0]
    mcp(server, "initialize", {protocolVersion: "2025-06-18"})
    if kind == "choices"
      reply(id, {sessionId: "first", configOptions: choices(mode, "reef", "normal")})
      return server
    end
    if kind == "config"
      reply(id, {sessionId: "first", configOptions: [mode_choice(mode)]})
      return server
    end
    modes = [{id: "default", name: "Default"}]
    modes << {id: "plan", name: "Plan"} unless kind == "unsafe"
    state = {sessionId: "first", modes: {currentModeId: mode, availableModes: modes}}
    if kind == "legacy"
      available = [{modelId: "reef", name: "Coral Reef"}, {modelId: "tide", name: "High Tide"}]
      reply(id, state.merge({models: {currentModelId: selected, availableModels: available}}))
    else
      reply(id, state)
    end
    server
  end

  def self.mode_choice(mode)
    {id: "permission", name: "Mode", category: "mode", type: "select", currentValue: mode, options: [{name: "Plan", value: "plan"}, {name: "Default", value: "default"}]}
  end

  def self.choices(mode, model, effort)
    models = [{value: "reef", name: "Coral Reef"}, {value: "tide", name: "High Tide"}]
    16.times { |index| models << {value: "other-#{index}", name: "Extra #{index}"} }
    levels = [{value: "normal", name: "Normal"}]
    levels << {value: "max", name: "Extra high"} if model == "tide"
    [mode_choice(mode),
     {id: "provider-model", category: "model", type: "select", currentValue: model,
      options: [{group: "Available", options: models}]},
     {id: "effort", category: "thought_level", type: "select", currentValue: effort, options: levels}]
  end

  def self.handshake(id, kind)
    return if kind == "silent"
    File.write("agent-started", "yes") if kind == "history"
    reply(id, {protocolVersion: 1, agentCapabilities: {loadSession: kind == "history", promptCapabilities: {embeddedContext: kind != "text"}, mcpCapabilities: {http: kind != "stdio"}}})
  end

  def self.load_session(id, params)
    raise "wrong conversation" unless params["sessionId"] == "first"
    server = params["mcpServers"][0]
    mcp(server, "initialize", {protocolVersion: "2025-06-18"})
    File.write("loaded", params["sessionId"].as_s)
    send_update({sessionUpdate: "user_message_chunk", content: {type: "text", text: "Use the provided client tools for changes and commands. Read targets first. Never bypass client permissions. Prefer Garnet tools for live project files, scene and diagnostics. Open buffers are unsaved drafts. Bash sees saved files."}})
    uri = "garnet://workshop/Entity%20%C2%B7%20Boat"
    context = "#{uri}\n<context ref=\"#{uri}\">\n#{"raw attachment text" * 1000}\n</context>"
    send_update({sessionUpdate: "user_message_chunk", content: {type: "text", text: context}})
    send_update({sessionUpdate: "user_message_chunk", content: {type: "text", text: "Check the "}})
    send_update({sessionUpdate: "user_message_chunk", content: {type: "text", text: "hull"}})
    send_update({sessionUpdate: "agent_message_chunk", content: {type: "text", text: "**Replay "}})
    send_update({sessionUpdate: "tool_call", toolCallId: "old", title: "Previous operation", status: "in_progress"})
    send_update({sessionUpdate: "agent_message_chunk", content: {type: "text", text: "complete**"}})
    modes = [{id: "default", name: "Default"}, {id: "plan", name: "Plan"}]
    available = [{modelId: "reef", name: "Coral Reef"}, {modelId: "tide", name: "High Tide"}]
    reply(id, {modes:  {currentModeId: "default", availableModes: modes},
               models: {currentModelId: "reef", availableModels: available}})
    server
  end

  class Turns
    getter count = 0
    @approval : JSON::Any?
    @held : JSON::Any?

    def approval?(msg, id) : Bool
      return false unless (pending = @approval) && id == "approval"
      File.write("outcome", msg["result"]["outcome"]["outcome"].as_s)
      AdapterFixture.reply(pending, {stopReason: "cancelled"})
      @approval = nil
      true
    end

    def hold?(id, question, blocks) : Bool
      @count += 1
      if File.exists?("record-prompts")
        File.open("record-prompts", "a") { |log| log.puts({turn: count, question: question, blocks: blocks}.to_json) }
      end
      raise "Concurrent prompt" if @held || @approval
      case question
      when "hold", "ignore cancel"
        @held = id if question == "hold"
        AdapterFixture.send_update({sessionUpdate: "agent_message_chunk", content: {type: "text", text: "Working on it"}})
      when "cancel"
        @approval = id
        puts({jsonrpc: "2.0", id: "approval", method: "session/request_permission",
              params: {sessionId: "first", toolCall: {toolCallId: "cmd", title: "Execute", kind: "execute", rawInput: {command: "echo 1"}},
                       options: [{kind: "allow_once", optionId: "allow", name: "Yes"}]}}.to_json)
        STDOUT.flush
      when "disconnect"
        Process.exit(0)
      else
        return false
      end
      true
    end

    def cancel : Nil
      File.write("cancelled", "yes")
      if turn = @held
        @held = nil
        AdapterFixture.send_update({sessionUpdate: "agent_message_chunk", content: {type: "text", text: "late chunk"}})
        AdapterFixture.reply(turn, {stopReason: "cancelled"})
      end
    end
  end

  def self.configure(kind, id, params, mode, model, effort)
    value = params["value"].as_s
    case params["configId"].as_s
    when "permission" then mode = value
    when "provider-model"
      model = value
      mode = "unsafe" if value == "other-14"
      effort = "normal"
    when "effort"
      raise "Unavailable effort" unless value == "normal" || (value == "max" && model == "tide")
      effort = value
    else
      raise "Unexpected config ID"
    end
    if kind == "choices"
      reply(id, {configOptions: choices(mode, model, effort)})
    else
      reply(id, {configOptions: [mode_choice(mode)]})
    end
    {mode, model, effort}
  end

  def self.prompt_response(kind, server, mode, turns, question, blocks, model, effort)
    if question == "update settings"
      model, effort = "tide", "max"
      send_update({sessionUpdate: "config_option_update", configOptions: choices(mode, model, effort)})
    elsif question == "invalid settings"
      send_update({sessionUpdate: "config_option_update", configOptions: [{id: "model", category: "model", type: "select", options: [1]}]})
    end
    message = kind.in?("choices", "legacy") ? "#{mode}/#{turns.count} #{model} #{effort}" : respond(server, question, mode, turns.count, blocks)
    {message, model, effort}
  end

  def self.run(kind : String)
    tools = nil
    mode = "default"
    model = "reef"
    effort = "normal"
    turns = Turns.new
    while line = STDIN.gets
      msg = JSON.parse(line)
      id = msg["id"]?
      next if turns.approval?(msg, id)
      case msg["method"]?.try(&.as_s?)
      when "initialize"
        handshake(id, kind)
      when "session/new"
        model = msg["params"].as_h.fetch("model", JSON::Any.new("reef")).as_s
        tools = open_session(msg, kind, id, mode, model)
      when "session/load"
        tools = load_session(id, msg["params"])
      when "session/set_mode"
        mode = msg["params"]["modeId"].as_s
        reply(id, {} of String => String)
      when "session/set_config_option"
        mode, model, effort = configure(kind, id, msg["params"], mode, model, effort)
      when "session/prompt"
        blocks = msg["params"]["prompt"].as_a
        question = blocks.last["text"].as_s
        server = tools || raise "no server"
        next if turns.hold?(id, question, blocks)
        message, model, effort = prompt_response(kind, server, mode, turns, question, blocks, model, effort)
        send_update({sessionUpdate: "agent_message_chunk", content: {type: "text", text: "Reply "}})
        send_update({sessionUpdate: "tool_call_update", toolCallId: "one", status: "completed",
                     content: [{type: "diff", path: "pilot.cr", oldText: "wave", newText: "ignored"}]})
        send_update({sessionUpdate: "agent_message_chunk", content: {type: "text", text: message}})
        reply(id, {stopReason: "end_turn"})
      when "session/cancel"
        turns.cancel
      end
    end
  end
end

if ARGV.first? == "--garnet-agent-fixture"
  begin
    AdapterFixture.run(ARGV[1]? || "regular")
    Process.exit(0)
  rescue ex
    STDERR.puts ex
    Process.exit(1)
  end
end
