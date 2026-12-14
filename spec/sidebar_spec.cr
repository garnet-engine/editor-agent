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

private def sidebar(&)
  previous = %w[GARNET_ACP_COMMAND GARNET_ACP_ARGS GARNET_EDITOR_AGENT].to_h { |key| {key, ENV[key]?} }
  ENV["GARNET_EDITOR_AGENT"] = "1"
  ENV["GARNET_ACP_COMMAND"] = Process.executable_path
  ENV["GARNET_ACP_ARGS"] = ["--garnet-agent-fixture"].to_json
  WorkshopFixture.open do |editor, root|
    driver = SidebarDriver.new(editor)
    driver.click("toggle")
    yield driver, root
  end
ensure
  previous.try &.each { |key, value| ENV[key] = value }
end

describe Garnet::Editor::Agent::Sidebar do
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
      driver.editor.code_pane.open_file(File.join(root, "pilot.cr"))
      driver.click("file")
      driver.focused.should eq("agent:prompt")
      driver.prompt.text.should eq("still editing")
      driver.frame.find(test_id: "agent:reply").should be_empty
    end
  end

  it "attaches the current unsaved file explicitly and transfers a plan only on request" do
    sidebar do |driver, root|
      buf = driver.editor.code_pane.open_file(File.join(root, "pilot.cr")).as(Garnet::CodeEditor::CodeBuffer)
      buf.insert("live ")
      driver.click("file")
      driver.prompt.replace_all("read this")
      driver.click("send")
      driver.wait("reply")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("live wave")
      driver.click("build")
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
      driver.node("plan")[UI::Current]?.should_not be_nil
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

  it "accepts an explicit editor selection and streams a reply without switching modes" do
    sidebar do |driver, root|
      buf = driver.editor.code_pane.open_file(File.join(root, "pilot.cr")).as(Garnet::CodeEditor::CodeBuffer)
      buf.select(0, 4)
      driver.click("selection")
      driver.prompt.replace_all("first")
      driver.click("send")
      driver.wait("reply")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("Reply plan/1: bash=false wave")
      driver.editor.mode.should eq("scenes")
    end
  end

  it "keeps Build approval above the active mode and makes all four choices accessible" do
    sidebar do |driver, root|
      driver.width = 1080_f32
      driver.height = 680_f32
      driver.click("build")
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
      driver.click("yolo")
      driver.node("warning")[UI::Semantics].label.to_s.should contain("outside")
      driver.click("back")
      driver.node("plan")[UI::Current]?.should_not be_nil
      driver.click("yolo")
      driver.click("enable-yolo")
      driver.node("warning")[UI::Semantics].label.to_s.should contain("without approval")
      driver.prompt.replace_all("edit")
      driver.click("send")
      driver.wait("reply")
      File.read(File.join(root, "pilot.cr")).should eq("swell\n")
      driver.click("new")
      driver.node("plan")[UI::Current]?.should_not be_nil
    end
  end
end
