require "./spec_helper"
require "./fixtures/workshop"
require "../src/garnet-editor-agent"

private alias UI = Garnet::UI

private class SidebarDriver
  getter editor : Garnet::Editor::Workspace
  @router = UI::Router.new
  property width = 1440_f32
  property height = 900_f32

  def initialize(@editor)
  end

  def frame
    @editor.frame(width, height)
  end

  def node(name)
    frame.find(test_id: "agent:#{name}").first? || fail("No control #{name}")
  end

  def click(name : String)
    current = frame
    @router.present(current)
    target = current.find(test_id: name == "toggle" ? "toolbar:workspace.agent" : "agent:#{name}").first? || fail("No button #{name}")
    @router.activate(target).should be_true
  end

  def prompt
    node("prompt")[UI::Editable].field.buffer
  end

  def send_attachment(action : String)
    click(action)
    node("remove")
    prompt.replace_all("attachment blocks")
    click("send")
    wait("reply")
    JSON.parse(node("reply")[UI::Semantics].label.to_s.lchop("Reply ")).as_a
  end

  def bounds(name)
    frame.accessibility.find! { |item| item.test_id == "agent:#{name}" }.bounds
  end

  def choose_mode(name)
    pointer_click(node("mode"))
    pointer_click(frame.find(role: :menu_item, label: name).first)
  end

  def pointer_click(item)
    current = frame
    @router.present(current)
    box = current.accessibility.find! { |entry| entry.entity == item }.bounds
    @router.move(box.x + box.width / 2, box.y + box.height / 2)
    @router.down
    @router.up
  end

  def dismiss
    @router.present(frame)
    @router.escape.should be_true
  end

  def choose_next
    @router.present(frame)
    @router.navigate(:down).should be_true
    @router.activate.should be_true
  end

  def focused
    @router.present(frame)
    @router.focused_id
  end

  def wait(name : String)
    deadline = Time.instant + 8.seconds
    loop do
      @editor.poll_idle
      return if frame.find(test_id: "agent:#{name}").first?
      raise "Timeout waiting for #{name}" if Time.instant > deadline
      sleep 5.milliseconds
    end
  end
end

private def sidebar(*, project = false, &)
  previous = %w[GARNET_ACP_COMMAND GARNET_ACP_ARGS GARNET_EDITOR_AGENT].to_h { |key| {key, ENV[key]?} }
  ENV["GARNET_EDITOR_AGENT"] = "1"
  ENV["GARNET_ACP_COMMAND"] = Process.executable_path
  ENV["GARNET_ACP_ARGS"] = ["--garnet-agent-fixture"].to_json
  WorkshopFixture.open(project: project) do |editor, root|
    driver = SidebarDriver.new(editor)
    driver.click("toggle")
    yield driver, root
  end
ensure
  previous.try &.each { |key, value| ENV[key] = value }
end

describe Garnet::Editor::Agent::Sidebar do
  it "offers only the active editor mode's sources in the sidebar and command palette" do
    sidebar do |driver, root|
      driver.editor.code_pane.open_file(File.join(root, "pilot.cr"))
      driver.editor.select_node("boat")
      driver.prompt.replace_all("unsent")
      composer = driver.node("prompt")
      {"scenes" => %w[selection], "assets" => %w[selection],
       "profiler" => %w[file selection], "animation" => %w[file selection],
       "code" => %w[file selection diagnostics]}.each do |mode, sources|
        driver.editor.set_mode(mode)
        frame = driver.frame
        %w[file selection diagnostics].each do |key|
          frame.find(test_id: "agent:#{key}").size.should eq(sources.includes?(key) ? 1 : 0)
          driver.editor.commands["workspace.agent_#{key}"].enabled?.should eq(sources.includes?(key))
        end
        driver.prompt.text.should eq("unsent")
        driver.node("prompt").should eq(composer)
      end
      driver.editor.set_mode("scenes")
      driver.editor.run_command("workspace.agent_file").should be_false
      driver.frame.find(test_id: "agent:remove").should be_empty
    end
  end

  it "sends the recording explicitly chosen in Profiler and leaves ordinary file access unchanged" do
    sidebar do |driver, root|
      dir = File.join(root, ".garnet", "profiles")
      Dir.mkdir_p(dir)
      path = File.join(dir, "harbor trip.gprof")
      Garnet::Profile::Session.new.write(path)
      driver.editor.set_mode("profiler")
      driver.editor.open_profile_session(path)
      driver.click("file")
      driver.node("remove")
      driver.editor.set_mode("scenes")
      driver.frame.find(test_id: "agent:file").should be_empty
      driver.prompt.replace_all("attachment blocks")
      driver.click("send")
      driver.wait("reply")
      blocks = JSON.parse(driver.node("reply")[UI::Semantics].label.to_s.lchop("Reply ")).as_a
      blocks[1]["type"].should eq("resource_link")
      blocks[1]["uri"].as_s.should end_with("/.garnet/profiles/harbor%20trip.gprof")
      JSON.parse(blocks[2]["resource"]["text"].as_s)["frames"].should eq(0)
      expect_raises(ArgumentError) { Garnet::Editor::Agent::Files.new(root).read(path) }
    end
  end

  it "sends the asset file, controller or state node visible in the active view through ACP" do
    sidebar(project: true) do |driver, root|
      editor = driver.editor
      editor.select_node("boat")
      editor.code_pane.open_file(File.join(root, "pilot.cr"))
      editor.set_mode("assets")
      assets = editor.plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
      database = editor.mode_context.assets || fail("Missing asset database")
      assets.select_asset(database.entry("rock").guid)
      asset = driver.send_attachment("selection")
      asset[1]["uri"].as_s.should end_with("/assets/boat.anim.json")
      JSON.parse(asset[2]["resource"]["text"].as_s)["assets"][0]["id"].should eq("rock")

      editor.set_mode("animation")
      animation = editor.plugins.mode("animation").mode.as(Garnet::Editor::AnimationMode)
      animation.open_asset("controller").should be_true
      driver.frame
      controller = driver.send_attachment("file")
      controller[1]["uri"].as_s.should end_with("/assets/boat.animgraph.json")
      JSON.parse(controller[2]["resource"]["text"].as_s)["layers"][0]["name"].should eq("base")

      canvas = animation.graph_editor || fail("Missing state machine")
      idle = Garnet::Editor::AnimationGraphProjection.node_id_for_state(canvas.graph, "idle") || fail("Missing idle")
      canvas.selection.replace(nodes: [idle])
      selection = driver.send_attachment("selection")
      selection.map(&.["type"].as_s).should eq(%w[text resource text])
      JSON.parse(selection[1]["resource"]["text"].as_s)["nodes"][0]["state"]["name"].should eq("idle")
    end
  end

  it "does not substitute a hidden scene selection for an empty code selection" do
    sidebar do |driver, root|
      driver.editor.select_node("boat")
      driver.editor.set_mode("code")
      driver.editor.code_pane.open_file(File.join(root, "pilot.cr"))
      driver.click("selection")
      driver.frame.find(test_id: "agent:remove").should be_empty
    end
  end

  it "puts one mode selector below the draft, beside Send, and opens the menu inside the window" do
    sidebar do |driver, _|
      driver.width = 950_f32
      driver.height = 560_f32
      driver.prompt.replace_all("keep this draft")
      selector = driver.node("mode")
      selector[UI::Semantics].role.should eq(UI::Role::ComboBox)
      selector[UI::Semantics].label.to_s.should contain("Plan")
      field, mode, send = driver.bounds("prompt"), driver.bounds("mode"), driver.bounds("send")
      mode.y.should be >= field.y + field.height
      mode.x.should be_close(field.x, 1_f32)
      mode.y.should be_close(send.y, 1_f32)
      (mode.x + mode.width).should be < send.x
      %w[Plan Build YOLO].each { |name| driver.frame.find(role: :button, label: name).should be_empty }
      driver.click("mode")
      entries = driver.frame.accessibility.select(&.role.menu_item?)
      entries.map(&.label).should eq(%w[Plan Build YOLO])
      entries.each do |entry|
        entry.bounds.y.should be >= 0
        (entry.bounds.y + entry.bounds.height).should be <= mode.y
      end
      driver.dismiss
      driver.frame.find(role: :menu_item).should be_empty
      driver.choose_mode("Build")
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Build")
      driver.prompt.text.should eq("keep this draft")
      driver.frame.find(role: :menu_item).should be_empty
      driver.focused.should eq("agent:prompt")
    end
  end

  it "dismisses an open mode menu when hidden and lets the keyboard choose Build" do
    sidebar do |driver, _|
      driver.click("mode")
      driver.frame.find(role: :menu_item, label: "Plan").first[UI::Current]?.should_not be_nil
      driver.editor.run_command("workspace.agent")
      driver.frame.find(role: :menu_item).should be_empty
      driver.editor.run_command("workspace.agent")
      driver.frame.find(role: :menu_item).should be_empty
      driver.click("mode")
      driver.choose_next
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Build")
      driver.click("mode")
      driver.frame.find(role: :menu_item, label: "Build").first[UI::Current]?.should_not be_nil
    end
  end

  it "keeps the Agent toggle on the right edge of the global bar and reflects sidebar visibility" do
    sidebar do |driver, _|
      driver.editor.plugins.modes.each do |info|
        driver.editor.set_mode(info.id)
        [true, false].each do |open|
          frame = driver.frame
          toggle = frame.find(test_id: "toolbar:workspace.agent").first
          box = frame.accessibility.find! { |item| item.entity == toggle }.bounds
          (box.x + box.width).should be_close(driver.width - 6_f32, 1_f32)
          box.width.should eq(26_f32)
          toggle[UI::DockToggle]?.should_not be_nil
          toggle[UI::Semantics].label.should eq(open ? "Collapse Agent" : "Expand Agent")
          driver.click("toggle")
          driver.editor.sidebar_open?.should eq(!open)
        end
      end
    end
  end

  it "attaches the visible scene selection when Code has a different selection" do
    sidebar do |driver, root|
      buf = driver.editor.code_pane.open_file(File.join(root, "pilot.cr")).as(Garnet::CodeEditor::CodeBuffer)
      buf.select(0, 4)
      driver.editor.select_node("boat")
      driver.click("selection")
      driver.prompt.replace_all("first")
      driver.click("send")
      driver.wait("reply")
      driver.node("reply")[UI::Semantics].label.to_s.should contain(%(["boat"]))
      driver.node("reply")[UI::Semantics].label.to_s.should contain(%("name":"Boat"))
      driver.editor.set_mode("code")
      driver.click("selection")
      driver.prompt.replace_all("second")
      driver.click("send")
      driver.wait("reply")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("bash=false wave")
    end
  end

  it "focuses the composer on explicit open or attachment, without submitting the draft" do
    sidebar do |driver, root|
      driver.focused.should eq("agent:prompt")
      driver.prompt.replace_all("still editing")
      driver.editor.set_mode("code")
      driver.editor.code_pane.open_file(File.join(root, "pilot.cr"))
      driver.click("file")
      driver.focused.should eq("agent:prompt")
      driver.prompt.text.should eq("still editing")
      driver.frame.find(test_id: "agent:reply").should be_empty
    end
  end

  it "attaches the current unsaved file explicitly and transfers a plan only on request" do
    sidebar do |driver, root|
      driver.editor.set_mode("code")
      buf = driver.editor.code_pane.open_file(File.join(root, "pilot.cr")).as(Garnet::CodeEditor::CodeBuffer)
      buf.insert("live ")
      driver.click("file")
      driver.prompt.replace_all("read this")
      driver.click("send")
      driver.wait("reply")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("live wave")
      driver.choose_mode("Build")
      driver.frame.find(test_id: "agent:remove").should be_empty
      driver.click("last-plan")
      driver.prompt.replace_all("implement this")
      driver.click("send")
      driver.wait("reply")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("Reply plan/1")
    end
  end

  it "reserves a separate column in all modes, preserving the Plan draft when hidden" do
    sidebar do |driver, _|
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Plan")
      driver.prompt.replace_all("Check this draft")
      driver.editor.plugins.modes.each do |info|
        driver.editor.set_mode(info.id)
        current = driver.frame
        panel = current.elements.find! { |e| e[1] == "agent:sidebar" }.last
        content = current.elements.find! { |e| e[1] == "mode:#{info.id}" }.last
        (content.x + content.width).should be <= panel.x
        panel.width.should be > 260_f32
        driver.prompt.text.should eq("Check this draft")
      end
      driver.click("toggle")
      driver.editor.sidebar_open?.should be_false
      driver.click("toggle")
      driver.prompt.text.should eq("Check this draft")
    end
  end

  it "never attaches a hidden code selection when Scenes has no entity selected" do
    sidebar do |driver, root|
      buf = driver.editor.code_pane.open_file(File.join(root, "pilot.cr")).as(Garnet::CodeEditor::CodeBuffer)
      buf.select(0, 4)
      driver.click("selection")
      driver.frame.find(test_id: "agent:remove").should be_empty
      driver.prompt.replace_all("first")
      driver.click("send")
      driver.wait("reply")
      driver.node("reply")[UI::Semantics].label.to_s.should eq("Reply plan/1: bash=false")
      driver.editor.mode.should eq("scenes")
    end
  end

  it "keeps Build approval above the active mode and makes all four choices accessible" do
    sidebar do |driver, root|
      driver.width = 1080_f32
      driver.height = 680_f32
      driver.choose_mode("Build")
      driver.prompt.replace_all("edit")
      driver.click("send")
      driver.click("toggle")
      driver.editor.set_mode("code")
      driver.wait("allow-once")
      driver.node("detail")[UI::Semantics].label.to_s.should contain("-wave\n+swell")
      %w[allow-once allow-session allow-always deny].each do |id|
        driver.frame.box(driver.node(id)).width.should be > 10_f32
      end
      File.read(File.join(root, "pilot.cr")).should eq("wave\n")
      driver.click("deny")
      driver.wait("reply")
      File.read(File.join(root, "pilot.cr")).should eq("wave\n")
      driver.prompt.replace_all("edit")
      driver.click("send")
      driver.wait("allow-once")
      driver.click("allow-once")
      driver.wait("reply")
      File.read(File.join(root, "pilot.cr")).should eq("swell\n")
    end
  end

  it "asks before switching to YOLO, keeps a warning visible, and defaults a new chat to Plan" do
    sidebar do |driver, root|
      driver.choose_mode("YOLO")
      driver.node("warning")[UI::Semantics].label.to_s.should contain("outside")
      driver.click("back")
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Plan")
      driver.choose_mode("YOLO")
      driver.click("enable-yolo")
      driver.node("mode")[UI::Semantics].label.to_s.should contain("YOLO")
      driver.node("warning")[UI::Semantics].label.to_s.should contain("without approval")
      driver.prompt.replace_all("edit")
      driver.click("send")
      driver.wait("reply")
      File.read(File.join(root, "pilot.cr")).should eq("swell\n")
      driver.click("new")
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Plan")
    end
  end
end
