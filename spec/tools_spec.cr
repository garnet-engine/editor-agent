require "./spec_helper"
require "./fixtures/workshop"
require "../src/garnet-editor-agent/tools"

private alias A = Garnet::Editor::Agent
private alias M = Garnet::Editor::MCP

private def with_tools(mode : A::Mode, *, project = false, &)
  WorkshopFixture.open(project: project) do |editor, root|
    services = A::Services.new(A::Files.new(root, editor.code_pane),
      A::Permissions.new(mode, File.join(root, ".test-grants")), A::Mailbox.new)
    tools = A::Tools.new(services, editor)
    services.begin_turn("turn")
    begin
      yield tools, services, editor, root
    ensure
      services.finish_turn
      tools.close
      services.mailbox.close
    end
  end
end

private def use_tool(tools, services, name, input = "{}", choice : A::Decision? = nil, jobs : Garnet::Editor::JobRunner? = nil)
  result = Channel(M::Reply).new(1)
  tools.entries.find! { |entry| entry.name == name }.run.call(JSON.parse(input).as_h, ->(reply : M::Reply) { result.send(reply); nil })
  deadline = Time.instant + 5.seconds
  loop do
    jobs.try &.poll
    services.mailbox.poll
    if services.permissions.pending
      services.permissions.resolve(choice || fail "unexpected request")
      choice = nil
    end
    select
    when answer = result.receive
      return answer
    else
      fail "tool did not finish" if Time.instant > deadline
      Fiber.yield
    end
  end
end

describe A::Tools do
  it "searches a snapshot of open drafts off the editor thread and drops results on cancellation" do
    with_tools(A::Mode::Plan) do |tools, services, editor, root|
      draft = editor.code_pane.open_file(File.join(root, "pilot.cr")).as(Garnet::CodeEditor::CodeBuffer)
      draft.insert("unsaved ")
      result = Channel(M::Reply).new(1)
      search = tools.entries.find! { |entry| entry.name == "search_files" }
      run = -> { search.run.call(JSON.parse(%({"query":"unsaved"})).as_h, ->(reply : M::Reply) { result.send(reply); nil }) }
      run.call
      editor.mode_context.jobs.active?.should be_true
      draft.undo
      editor.mode_context.jobs.wait(4.seconds).should be_true
      result.receive.content.first["text"].as_s.should contain("unsaved wave")
      run.call
      services.finish_turn
      services.begin_turn("turn")
      editor.mode_context.jobs.wait(4.seconds).should be_true
      result.receive.error.should be_true
    end
  end

  it "does not execute a delayed MCP mutation in another prompt with the same session ID" do
    with_tools(A::Mode::Yolo) do |tools, services, _, root|
      result = Channel(M::Reply).new(1)
      tool = tools.entries.find! { |entry| entry.name == "write_file" }
      args = JSON.parse(%({"path":"oops.cr","content":"stale"})).as_h
      tool.run.call(args, ->(reply : M::Reply) { result.send(reply); nil })
      services.finish_turn
      services.begin_turn("turn")
      deadline = Time.instant + 4.seconds
      loop do
        services.mailbox.poll
        select
        when answer = result.receive
          answer.error.should be_true
          break
        else
          fail "tool did not finish" if Time.instant > deadline
          Fiber.yield
        end
      end
      File.exists?(File.join(root, "oops.cr")).should be_false
    end
  end

  it "gives Plan only project reads and a subset of Workshop's read-only operations" do
    with_tools(A::Mode::Plan) do |tools, services, editor, _|
      names = tools.entries.map(&.name)
      %w[list_files read_file search_files list_commands get_mode_context render_material_preview get_state get_scene find_nodes get_preview get_diagnostics].each { |name| names.should contain(name) }
      %w[get_profile_summary get_profile_timeline get_profile_call_tree get_profile_gpu get_profile_span_source].each do |name|
        names.should contain(name)
        entry = tools.entries.find!(&.name.==(name))
        entry.input_schema["properties"].as_h.has_key?("path").should be_false
        denied = use_tool(tools, services, name, %({"path":"outside.gprof", "name":"game.ai"}))
        denied.error.should be_true
        denied.content.first["text"].as_s.should contain("currently open profile")
      end
      %w[run_command reveal_reference control_animation compile_material start_preview apply_operations write_file edit_file bash save_document select].each { |name| names.should_not contain(name) }
      state = use_tool(tools, services, "get_state")
      state.structured.try(&.["mode"].as_s).should eq(editor.mode)
      use_tool(tools, services, "read_file", %({"path":".garnet/mcp.json"})).error.should be_true
      use_tool(tools, services, "search_files", %({"query":"wave"}), jobs: editor.mode_context.jobs).content.first["text"].as_s.should contain("pilot.cr")
      services.finish_turn
      use_tool(tools, services, "get_scene").error.should be_true
    end
  end

  it "discovers every tab and its palette without switching or leaking sidebar commands" do
    with_tools(A::Mode::Plan) do |tools, services, editor, _|
      editor.commands.register("workspace.agent_test", "Agent test") { raise "should not run" }
      active = editor.mode
      %w[scenes assets animation code profiler ui materials].each do |id|
        args = {mode: id}.to_json
        state = use_tool(tools, services, "get_mode_context", args).structured || fail "Missing #{id} context"
        state["mode"].as_s.should eq(id)
        state["attachments"].as_a.map(&.as_s).should contain("selection") unless id == "materials"
        commands = use_tool(tools, services, "list_commands", args).structured || fail "Missing palette"
        ids = commands.as_a.map(&.["id"].as_s)
        ids.should contain("workspace.mode.#{id}")
        ids.should_not contain("workspace.agent_test")
        ids.should_not contain("workspace.command_palette")
        ids.should contain("materials.show_generated") if id == "materials"
        ids.should contain("ui.flow") if id == "ui"
        editor.mode.should eq(active)
      end
      use_tool(tools, services, "get_mode_context", %({"mode":"missing"})).error.should be_true
    end
  end

  it "reads selected draft text in Plan without exposing hidden files or full buffers" do
    with_tools(A::Mode::Plan) do |tools, services, editor, root|
      editor.open_source(File.join(root, "pilot.cr")).should be_true
      draft = editor.code_pane.active_buffer || fail "Missing buffer"
      draft.insert("draft ")
      draft.select(5, 0)
      state = use_tool(tools, services, "get_state").structured || fail "Missing state"
      state["active_context"]["path"].as_s.should eq("pilot.cr")
      state["active_context"].as_h.has_key?("selection").should be_false
      context = use_tool(tools, services, "get_mode_context").structured || fail "Missing selection"
      context["selection"]["text"].as_s.should eq("draft")
      context["range"].as_a.map(&.as_i).should eq([0, 5])
      hidden = File.join(root, ".secret.cr")
      File.write(hidden, "secret")
      editor.open_source(hidden).should be_true
      editor.code_pane.active_buffer.try(&.select(6, 0))
      context = use_tool(tools, services, "get_mode_context").structured || fail "Missing context"
      context["path"].raw.should be_nil
      context["selection"].raw.should be_nil
    end
  end

  it "gates palette actions by command and mode, rechecking the target before execution" do
    with_tools(A::Mode::Build) do |tools, services, editor, _|
      called = 0
      editor.commands.register("workspace.agent_test", "Agent test") { called += 1 }
      editor.commands.register("test.action", "Review test") { called += 1 }
      editor.commands.register("test.disabled", "Unavailable", enabled: -> { false }) { called += 1 }
      %w[workspace.agent_test workspace.command_palette test.disabled unknown].each do |id|
        use_tool(tools, services, "run_command", {id: id}.to_json).error.should be_true
      end
      args = %({"id":"test.action","mode":"scenes"})
      use_tool(tools, services, "run_command", args, :deny).error.should be_true
      result = Channel(M::Reply).new(1)
      run = tools.entries.find!(&.name.==("run_command"))
      run.run.call(JSON.parse(args).as_h, ->(reply : M::Reply) { result.send(reply); nil })
      services.permissions.pending.try(&.detail).to_s.should contain("Review test")
      editor.mode_context.select(["boat"])
      services.permissions.resolve(:once)
      result.receive.error.should be_true
      called.should eq(0)
      use_tool(tools, services, "run_command", args, :session).error.should be_false
      use_tool(tools, services, "run_command", args).error.should be_false
      use_tool(tools, services, "run_command", %({"id":"test.action","mode":"code"}), :deny).error.should be_true
      called.should eq(2)
      use_tool(tools, services, "run_command", %({"id":"workspace.mode.ui"}), :once).error.should be_false
      editor.mode.should eq("ui")
    end
  end

  it "navigates widgets and graph nodes under review and runs a hidden tab command" do
    with_tools(A::Mode::Build, project: true) do |tools, services, editor, _|
      widget = %({"target":"garnet://ui/hud/play"})
      use_tool(tools, services, "reveal_reference", widget, :deny).error.should be_true
      editor.mode.should eq("scenes")
      focus = use_tool(tools, services, "reveal_reference", widget, :once)
      focus.structured.try(&.["primary"].as_s).should eq("play")
      editor.mode.should eq("ui")
      graph = %({"target":"garnet://materials/water/out"})
      use_tool(tools, services, "reveal_reference", graph, :once).error.should be_false
      context = use_tool(tools, services, "get_mode_context").structured || fail "No graph"
      context["ids"].as_a.map(&.as_s).should eq(["out"])
      editor.set_mode("ui")
      materials = editor.plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
      before = materials.show_generated?
      use_tool(tools, services, "run_command", %({"id":"materials.show_generated"}), :once).error.should be_false
      materials.show_generated?.should_not eq(before)
      editor.mode.should eq("ui")
    end
  end

  it "edits widget and shader drafts by revision through the same tools used for selections" do
    with_tools(A::Mode::Build, project: true) do |tools, services, editor, root|
      editor.reveal_reference("garnet://ui/hud/play").should be_true
      screen = use_tool(tools, services, "get_mode_context").structured || fail "Missing screen"
      op = {op: "set_style", id: screen["primary"], values: {padding: 16}}
      edit = {document: screen["document"], revision: screen["revision"], operations: [op]}.to_json
      use_tool(tools, services, "apply_document_operations", edit, :once).error.should be_false
      use_tool(tools, services, "apply_document_operations", edit).error.should be_true
      selected = use_tool(tools, services, "get_mode_context").structured || fail "Missing widget"
      JSON.parse(selected["selection"]["text"].as_s)["style"]["padding"].as_i.should eq(16)

      editor.reveal_reference("garnet://materials/foam").should be_true
      shader = use_tool(tools, services, "get_document", %({"document":"foam"})).structured || fail "Missing shader"
      source = shader["value"]["source"].as_s
      change = {op: "set_source", source: "// Shader test\n#{source}"}
      edit = {document: shader["document"], revision: shader["revision"], operations: [change]}.to_json
      use_tool(tools, services, "apply_document_operations", edit, :once).error.should be_false
      editor.frame(1280_f32, 840_f32)
      materials = editor.plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
      buffer = materials.shader_code_pane.try(&.active_buffer) || fail "Missing shader buffer"
      buffer.select(14, 0)
      current = use_tool(tools, services, "get_mode_context").structured || fail "Missing shader context"
      current["selection"]["text"].as_s.should eq("// Shader test")
      File.read(File.join(root, "assets", "foam.slang")).should eq(source)
    end
  end

  it "uses verified targets and runs palette commands in YOLO" do
    with_tools(A::Mode::Yolo) do |tools, services, editor, _|
      use_tool(tools, services, "run_command", %({"id":"workspace.mode.materials"})).error.should be_false
      editor.mode.should eq("materials")
      focus = use_tool(tools, services, "reveal_reference", %({"target":"garnet://code/pilot.cr#L1"}))
      focus.structured.try(&.["selection"]["text"].as_s).should eq("wave")
      target = focus.structured.try(&.["selection"]["target"].as_s) || fail "Missing code link"
      buffer = editor.code_pane.active_buffer || fail "Missing buffer"
      buffer.select(0, 0)
      use_tool(tools, services, "reveal_reference", {target: target}.to_json).error.should be_false
      buffer.selected_text.should eq("wave")
      buffer.insert("changed")
      editor.set_mode("scenes")
      use_tool(tools, services, "reveal_reference", {target: target}.to_json).error.should be_true
      use_tool(tools, services, "reveal_reference", %({"target":"garnet://code/%2e%2e/pilot.cr"})).error.should be_true
      editor.mode.should eq("scenes")
    end
  end

  it "lets Plan investigate only recorded names and leaves the general Workshop schema intact" do
    with_tools(A::Mode::Plan) do |tools, services, editor, root|
      File.write(File.join(root, "pilot.cr"), %(world.schedule.add(:update, name: "pilot.turn") { |w, _| turn(w) }))
      editor.live_profiler.record
      editor.live_profiler.record_frame(interval_ms: 18.0, spans: [
        Garnet::Editor::Profiler::SpanInput.new("pilot.turn", "update", 1.0, 3.0),
      ])
      span = use_tool(tools, services, "get_profile_span_source", %({"name":"pilot.turn", "frame":0}))
      span.error.should be_false
      span.structured.try(&.["source"]["matches"][0]["path"]).should eq("pilot.cr")
      use_tool(tools, services, "get_profile_span_source", %({"name":"host.layout"})).error.should be_true
      editor.mcp_tools.find!(&.name.==("get_profile_summary")).input_schema["properties"].as_h.has_key?("path").should be_true
    end
  end

  it "requests approval for scene operations and keeps them undoable" do
    with_tools(A::Mode::Build) do |tools, services, editor, _|
      names = tools.entries.map(&.name)
      names.should contain("run_command")
      original = editor.document.to_json
      op = %({"revision":#{editor.document.revision},"operations":[{"op":"rename","node":"boat","name":"Paraw"}]})
      use_tool(tools, services, "apply_operations", op, :deny).error.should be_true
      editor.document.to_json.should eq(original)
      use_tool(tools, services, "apply_operations", op, :once).error.should be_false
      editor.document.to_json.should contain("Paraw")
      use_tool(tools, services, "apply_operations", op).error.should be_true
      editor.run_command("workspace.undo")
      editor.document.to_json.should eq(original)
    end
  end

  it "gates write, edit and Bash separately, and prevents unapproved changes" do
    with_tools(A::Mode::Build) do |tools, services, _, root|
      use_tool(tools, services, "write_file", %({"path":"new.cr","content":"draft"}), :deny).error.should be_true
      File.exists?(File.join(root, "new.cr")).should be_false
      use_tool(tools, services, "edit_file", %({"path":"pilot.cr","old_text":"wave","new_text":"swell"}), :once).error.should be_false
      File.read(File.join(root, "pilot.cr")).should eq("swell\n")
      use_tool(tools, services, "bash", %({"command":"printf ok"}), :once).content.first["text"].as_s.should contain("ok")
    end
  end

  it "runs YOLO calls without user interaction" do
    with_tools(A::Mode::Yolo) do |tools, services, _, root|
      use_tool(tools, services, "write_file", %({"path":"yolo.cr","content":"hello"})).error.should be_false
      use_tool(tools, services, "bash", %({"command":"cat yolo.cr"})).content.first["text"].as_s.should contain("hello")
      File.read(File.join(root, "yolo.cr")).should eq("hello")
    end
  end
end
