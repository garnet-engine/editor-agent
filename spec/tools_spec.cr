require "./spec_helper"
require "./fixtures/workshop"
require "../src/garnet-editor-agent/tools"

private alias A = Garnet::Editor::Agent
private alias M = Garnet::Editor::MCP

private def with_tools(mode : A::Mode, &)
  WorkshopFixture.open do |editor, root|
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
      %w[list_files read_file search_files get_state get_scene find_nodes get_preview get_diagnostics].each { |name| names.should contain(name) }
      %w[get_profile_summary get_profile_timeline get_profile_call_tree get_profile_gpu get_profile_span_source].each do |name|
        names.should contain(name)
        entry = tools.entries.find!(&.name.==(name))
        entry.input_schema["properties"].as_h.has_key?("path").should be_false
        denied = use_tool(tools, services, name, %({"path":"outside.gprof", "name":"game.ai"}))
        denied.error.should be_true
        denied.content.first["text"].as_s.should contain("currently open profile")
      end
      %w[run_command start_preview apply_operations write_file edit_file bash save_document select].each { |name| names.should_not contain(name) }
      state = use_tool(tools, services, "get_state")
      state.structured.try(&.["mode"].as_s).should eq(editor.mode)
      use_tool(tools, services, "read_file", %({"path":".garnet/mcp.json"})).error.should be_true
      use_tool(tools, services, "search_files", %({"query":"wave"}), jobs: editor.mode_context.jobs).content.first["text"].as_s.should contain("pilot.cr")
      services.finish_turn
      use_tool(tools, services, "get_scene").error.should be_true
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
      names.should_not contain("run_command")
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
