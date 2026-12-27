require "./stdio"
require "garnet-scene-data/editor/workspace"
require "./services"
require "./replay"

module Garnet::Editor::Agent
  # A separate, short-lived MCP server. Never hand the adapter the general
  # editor token, unrestricted command dispatcher or a way to change its own permissions.
  class Tools
    alias Args = Hash(String, JSON::Any)
    alias Reply = MCP::Reply
    alias Answer = Proc(Reply, Nil)
    READS = %w[get_mode_context list_commands render_material_preview get_state get_scene get_schema find_nodes get_preview list_assets find_assets
      get_asset list_documents get_document get_document_schema get_profile_summary get_profile_timeline
      get_profile_call_tree get_profile_gpu get_profile_span_source]
    EDITS = %w[apply_operations apply_document_operations]

    ACTIONS = %w[run_command reveal_reference select control_animation compile_material]

    getter entries = [] of MCP::Tool
    @server : MCP::Server?
    @scans = Set(Job).new

    def initialize(@services : Services, @workspace : Workspace)
      writable = !@services.permissions.mode.plan?
      register_files(writable)
      @workspace.mcp_tools.each do |tool|
        if READS.includes?(tool.name)
          register_read(tool)
        elsif writable && EDITS.includes?(tool.name)
          register_edit(tool)
        elsif writable && ACTIONS.includes?(tool.name)
          register_action(tool)
        end
      end
    end

    def start(*, http = true) : ACP::MCPServerConfig
      server = MCP::Server.new(@entries, server_name: "garnet-workshop",
        instructions: "Use these project tools for live drafts and editor state. Check get_mode_context for selections and list_commands for palette actions. Read before editing. Open files remain unsaved. Pass the current revision for Workshop edits." + Message::PROFILER)
      url = server.start
      @server = server
      return Stdio.config(url, server.token) unless http
      ACP::MCPServerConfig.http("garnet", url, {"Authorization" => "Bearer #{server.token}"})
    end

    def poll : Nil
      @server.try &.process
    end

    def stop_scans : Nil
      @scans.each(&.cancel)
    end

    def close : Nil
      stop_scans
      @server.try &.close
      @server = nil
    end

    private def register_files(writable : Bool) : Nil
      files = @services.files
      scan_tool("list_files", "List project files. Optional directory and filename glob, up to 150 results.", %w[path glob])
      text_tool("read_file", "Read UTF-8 text, including an open draft. Line numbers start at 1.", %w[path line limit], %w[path]) do |args, _|
        files.read(args["path"].as_s, args["line"]?.try(&.as_i), args["limit"]?.try(&.as_i))
      end
      scan_tool("search_files", "Search literal text in files and live drafts. Optional directory and glob. Up to 8 MiB per search.", %w[query path glob], %w[query])
      text_tool("get_diagnostics", "Diagnostics for the active text buffer.", [] of String) do |_, _|
        pane = @workspace.code_pane
        if path = pane.active_path
          file = files.relative(files.path(path))
          pane.editor.diagnostics.map { |diag| "#{file}:#{diag.line + 1} #{diag.severity} #{diag.message}" }.join('\n')
        else
          "No active file"
        end
      end
      return unless writable
      text_tool("write_file", "Create or replace UTF-8 text. Changes to open files are undoable drafts.", %w[path content], %w[path content], async: true) do |args, id, token|
        @services.write(id, args["path"].as_s, args["content"].as_s, token: token)
      end
      text_tool("edit_file", "Replace one exact occurrence in a project file or live draft.", %w[path old_text new_text], %w[path old_text new_text], async: true) do |args, id, token|
        @services.write(id, args["path"].as_s, args["new_text"].as_s, args["old_text"].as_s, token: token)
      end
      text_tool("bash", "Run real Bash in the project, with an optional project working directory. Uses saved files. Two minute timeout.", %w[command cwd], %w[command], async: true) do |args, id, token|
        @services.bash(id, args["command"].as_s, string(args, "cwd", "."), token: token)
      end
    end

    private def string(args : Args, name : String, fallback : String) : String
      args[name]?.try(&.as_s) || fallback
    end

    private def scan_tool(name : String, description : String, fields : Array(String), required = [] of String) : Nil
      register(name, description, text_schema(fields, required)) do |args, reply, _|
        raise ArgumentError.new("Too many searches in progress") if @scans.size >= 4
        files = @services.files.for_scan
        dir = string(args, "path", ".")
        glob = string(args, "glob", "*")
        token = @services.turn
        job = @workspace.mode_context.jobs.submit("Agent · Search project", category: "Agent") do |progress|
          check = -> { progress.check! }
          if name == "list_files"
            files.list(dir, glob, check)
          else
            files.search(args["query"].as_s, dir, glob, check)
          end
        end
        @scans << job
        job.on_finish do |finished|
          @scans.delete(finished)
          if token != @services.turn
            reply.call(Reply.failure("Inactive agent turn"))
          elsif output = job.result
            reply.call(text(output))
          else
            reply.call(Reply.failure(finished.error.try(&.message) || "Search cancelled"))
          end
        end
      end
    end

    private def text_schema(fields : Array(String), required : Array(String)) : JSON::Any
      properties = fields.to_h { |field| {field, {"type" => field.in?("line", "limit") ? "integer" : "string"}} }
      JSON.parse({type: "object", properties: properties, required: required, additionalProperties: false}.to_json)
    end

    private def text_tool(name : String, description : String, fields : Array(String), required = [] of String,
                          *, async = false, &run : Args, String, Int64 -> String) : Nil
      register(name, description, text_schema(fields, required)) do |args, reply, id|
        token = @services.turn
        if async
          spawn do
            safely(reply) { reply.call(text(run.call(args, id, token))) }
          end
        else
          reply.call(text(run.call(args, id, token)))
        end
      end
    end

    private def text(value : String) : Reply
      Reply.new([JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(value)})])
    end

    private def register_read(tool : MCP::Tool) : Nil
      profile = tool.name.starts_with?("get_profile_")
      schema = tool.input_schema
      if profile
        schema = JSON.parse(schema.to_json)
        schema["properties"].as_h.delete("path")
      end
      register(tool.name, tool.description, schema) do |args, reply, _|
        if profile && args.has_key?("path")
          raise ArgumentError.new("Only the currently open profile is available")
        end
        if tool.name == "list_commands"
          tool.run.call(args, ->(result : Reply) do
            if rows = result.structured.try(&.as_a?)
              visible = rows.select { |row| available_command?(row["id"].as_s) }
              reply.call(Reply.json(JSON::Any.new(visible)))
            else
              reply.call(result)
            end
          end)
        else
          tool.run.call(args, reply)
        end
      end
    end

    # The agent cannot drive its own sidebar or attach content to a prompt.
    private def available_command?(id : String) : Bool
      command = @workspace.commands[id]? || return false
      !id.starts_with?("workspace.agent") && id != "workspace.command_palette" && command.category != "Agent"
    end

    private def action_target(name : String, args : Args)
      case name
      when "run_command"
        id = args["id"].as_s
        raise ArgumentError.new("Unavailable Workshop command") unless available_command?(id)
        command = @workspace.commands[id]
        raise ArgumentError.new("Command is disabled") unless command.enabled?
        acting = command.mode || string(args, "mode", @workspace.mode)
        {acting, "#{command.title} (#{id})", {id, acting}.to_json}
      when "reveal_reference"
        target = args["target"].as_s
        match = /\Agarnet:\/\/([a-z][a-z0-9_-]*)\//.match(target) || raise ArgumentError.new("Invalid Workshop reference")
        {match[1], "Follow Workshop reference", target}
      else
        acting = {"select" => "scenes", "control_animation" => "animation", "compile_material" => "materials"}[name]
        {acting, name, args.to_json}
      end
    end

    private def review_state(acting : String)
      visible = @workspace.mode
      context = @workspace.mode_snapshot(acting, selection: false)
      scene = @workspace.mode_snapshot("scenes", selection: false)
      {turn: @services.turn, scene_id: @workspace.document.object_id, scene: scene, target: context,
       visible: @workspace.mode_snapshot(visible, selection: false)}
    end

    private def register_action(tool : MCP::Tool) : Nil
      register(tool.name, tool.description, tool.input_schema) do |args, reply, _|
        acting, title, scope = action_target(tool.name, args)
        before = review_state(acting)
        detail = "#{title} · #{acting}\n#{args.to_pretty_json}\nTarget: #{before[:target].to_json}"
        summary = tool.name == "run_command" ? "This command in #{acting}" : "This exact Workshop request"
        @services.permissions.request(Action.new(tool.name, detail, scope, summary)) do |answer|
          safely(reply) do
            if !answer.allowed?
              reply.call(Reply.failure("Workshop action declined"))
            elsif before != review_state(acting) || {acting, title, scope} != action_target(tool.name, args)
              reply.call(Reply.failure("Workshop context changed during review. Read it again."))
            else
              tool.run.call(args, reply)
            end
          end
        end
      end
    end

    private def register_edit(tool : MCP::Tool) : Nil
      schema = JSON.parse(tool.input_schema.to_json)
      schema["required"].as_a << JSON::Any.new("revision")
      register(tool.name, tool.description + " Supply the current revision.", schema) do |args, reply, _|
        revision = args["revision"].as_i64
        target, identity, before = edit_target(tool.name, args)
        raise ArgumentError.new("The target has changed. Read it again.") unless before == revision
        request = Action.new(tool.name, "#{target}\n#{args.to_pretty_json}", target, "This Workshop document")
        @services.permissions.request(request) do |answer|
          safely(reply) do
            if !answer.allowed?
              reply.call(Reply.failure("Edit declined"))
            elsif {target, identity, before} != edit_target(tool.name, args)
              reply.call(Reply.failure("The target changed during review. Read it again."))
            else
              tool.run.call(args, reply)
            end
          end
        end
      end
    end

    private def edit_target(name : String, args : Args)
      if name == "apply_operations"
        id = @workspace.session.try(&.active_id)
        if args.has_key?("document") && args["document"].as_s != id
          raise ArgumentError.new("Use apply_document_operations for asset documents")
        end
        doc = @workspace.document
        {id || "Current scene", doc.object_id, doc.revision.to_i64}
      else
        id = args["document"].as_s
        file = @workspace.session.try(&.open_document?(id)) || raise ArgumentError.new("Read the document first")
        doc = file.asset_document
        {id, doc.object_id, doc.revision.to_i64}
      end
    end

    private def register(name : String, description : String, schema : JSON::Any, &run : Args, Answer, String -> Nil) : Nil
      @entries << MCP::Tool.new(name, description, schema, ->(args : Args, reply : Answer) do
        safely(reply) do
          id = @services.session_id || raise ArgumentError.new("No active agent turn")
          run.call(args, reply, id)
        end
      end)
    end

    private def safely(reply : Answer, &) : Nil
      yield
    rescue ex
      reply.call(Reply.failure(ex.message || "Tool failed"))
    end
  end
end
