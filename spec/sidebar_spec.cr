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

  def frame(delta = 250.milliseconds)
    @editor.frame(width, height, delta: delta)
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

  def send_message(text : String)
    prompt.replace_all(text)
    click("send")
  end

  def type_text(text : String)
    @router.present(frame)
    @router.text_input(text).should be_true
  end

  def press_enter(*, shift = false)
    @router.present(frame)
    @router.text_command(:newline, extend_selection: shift).should be_true
  end

  def scroll_queue_up(name)
    box = bounds(name)
    @router.present(frame)
    @router.wheel(box.x + box.width / 2, box.y + box.height / 2, -120_f32).should be < 0
  end

  def resize_panel(size : Float32)
    box = bounds("chat")
    @router.present(frame)
    @router.move(box.x - 3, 225_f32)
    @router.down
    @router.move(width - size - 3, 225_f32)
    frame
    @router.up
    frame
  end

  def scroll_menu(item)
    current = frame
    @router.present(current)
    box = current.accessibility.find! { |entry| entry.entity == item }.bounds
    @router.wheel(box.x + box.width / 2, box.y + box.height / 2, 800_f32).should be > 0
  end

  def send_attachment(action : String)
    click(action)
    node("remove")
    prompt.replace_all("attachment blocks")
    click("send")
    # The adapter streams "Reply " separately from its JSON payload.
    wait("new")
    JSON.parse(node("reply")[UI::Semantics].label.to_s.lchop("Reply ")).as_a
  end

  def bounds(name)
    item = frame.accessibility.find { |element| element.test_id == "agent:#{name}" } || fail("No visible bounds for #{name}")
    item.bounds
  end

  def choose_mode(name)
    pointer_click(node("mode"))
    pointer_click(frame.find(role: :menu_item, label: name).first)
  end

  def open_picker(id, entry)
    pointer_click(node(id))
    deadline = Time.instant + 8.seconds
    loop do
      @editor.poll_idle
      if item = frame.find(role: :menu_item, label: entry).first?
        return item
      end
      raise "Timeout waiting for #{entry} in #{id}" if Time.instant > deadline
      sleep 5.milliseconds
    end
  end

  def choose(id, entry)
    pointer_click(open_picker(id, entry))
    wait("new")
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

  def choose_next(count = 1)
    count.times do
      @router.present(frame)
      @router.navigate(:down).should be_true
    end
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

private def sidebar(*, project = false, kind = "regular", list = false, &)
  previous = %w[GARNET_ACP_COMMAND GARNET_ACP_ARGS GARNET_EDITOR_AGENT].to_h { |key| {key, ENV[key]?} }
  ENV["GARNET_EDITOR_AGENT"] = "1"
  ENV["GARNET_ACP_COMMAND"] = Process.executable_path
  ENV["GARNET_ACP_ARGS"] = ["--garnet-agent-fixture", kind].to_json
  WorkshopFixture.open(project: project) do |editor, root|
    driver = SidebarDriver.new(editor)
    driver.click("toggle")
    driver.click("new") unless list
    yield driver, root
  end
ensure
  previous.try &.each { |key, value| ENV[key] = value }
end

describe Garnet::Editor::Agent::Sidebar do
  it "keeps a full queue row readable along with all six references and the steering actions" do
    sidebar do |driver, root|
      driver.resize_panel(300_f32)
      driver.send_message("hold")
      driver.wait("reply")
      6.times do |index|
        path = File.join(root, "vessel-controller-#{index}.cr")
        File.write(path, "example")
        driver.editor.open_code_file(path)
        driver.click("file")
        if index == 2
          driver.frame.accessibility.count { |entry| entry.test_id == "agent:draft-attachment" }.should eq(3)
        end
      end
      driver.height = 560_f32
      driver.node("insert-reference-6")
      driver.bounds("send").height.should eq(28)
      driver.send_message("Compare the vessels")
      driver.frame.find(test_id: "agent:queued-attachment-0").size.should eq(6)
      driver.bounds("queued-0").width.should be >= 65
      driver.bounds("steer-0").width.should be > 45
      driver.bounds("unqueue-0").width.should be > 48
      driver.click("unqueue-0")
      driver.click("stop")
    end
  end

  it "keeps long draft names, insertion and removal on screen in the narrowest sidebar" do
    sidebar(project: true) do |driver, root|
      driver.resize_panel(300_f32)
      name = "Workshop-Width-With-Wide-Words-In-The-Name.cr"
      path = File.join(root, name)
      File.write(path, "boat")
      driver.editor.open_code_file(path)
      driver.click("file")
      remove = driver.bounds("remove")
      prompt = driver.bounds("prompt")
      (remove.x + remove.width).should be <= prompt.x + prompt.width
      driver.node("insert-reference-1")[UI::Semantics].label.to_s.should contain("Insert")
      driver.pointer_click(driver.node("insert-reference-1"))
      driver.prompt.text.should eq("[#{name}](#1)")
      driver.pointer_click(driver.node("remove"))
      driver.click("file")
      driver.node("insert-reference-2")
      driver.send_message("Compare [old](#1) with [new](#2)")
      driver.wait("new")
      driver.editor.set_mode("scenes")
      text = driver.frame.find(label: "Compare old with new").first[UI::RichCaption]
      text.on_link.try(&.call("#1"))
      driver.editor.mode.should eq("scenes")
      text.on_link.try(&.call("#2"))
      driver.editor.mode.should eq("code")
    end
  end

  it "navigates a legacy selection only if the saved text has one exact match" do
    sidebar do |driver, root|
      uri = "garnet://workshop/Selection%20%C2%B7%20pilot.cr"
      replay = Garnet::Editor::Agent::Replay.new
      block = ACP::Protocol::SessionUpdateContent.new("text", "#{uri}\n<context ref=\"#{uri}\">\nwave\n</context>why?")
      replay.receive(ACP::Protocol::SessionUpdateData.new("user_message_chunk", block))
      links = Garnet::Editor::Agent::Links.new(driver.editor, replay.finish.first.references)
      path = File.join(root, "pilot.cr")
      File.write(path, "海 wave and wave")
      links.open("#1")
      driver.editor.mode.should eq("scenes")
      File.write(path, "海 wave")
      links.open("#1")
      driver.editor.mode.should eq("code")
      driver.editor.code_pane.active_buffer.try(&.selected_text).should eq("wave")
    end
  end

  it "keeps reply links scoped to their turn and queued links separate from the draft" do
    sidebar(project: true) do |driver, root|
      editor = driver.editor
      editor.select_node("boat")
      driver.click("selection")
      driver.send_message("cite the first attachment")
      driver.wait("new")
      editor.open_code_file(File.join(root, "pilot.cr"))
      driver.click("file")
      driver.send_message("cite the first attachment")
      driver.wait("new")
      editor.select_node(nil)
      links = driver.frame.find(label: "Original selection")
      links.size.should eq(2)
      links.first[UI::RichCaption].on_link.try(&.call("#1"))
      editor.mode.should eq("scenes")
      editor.selection.should eq("boat")
      links.last[UI::RichCaption].on_link.try(&.call("#1"))
      editor.mode.should eq("code")
      driver.send_message("hold")
      driver.wait("reply")
      driver.click("file")
      driver.send_message("later")
      editor.set_mode("scenes")
      driver.prompt.replace_all("do not lose this")
      driver.click("queued-attachment-0")
      editor.mode.should eq("code")
      driver.prompt.text.should eq("do not lose this")
      driver.click("stop")
    end
  end

  it "flows compact references below the prompt and lets a click return to the captured entity" do
    sidebar(project: true) do |driver, _|
      editor = driver.editor
      editor.select_node("boat")
      driver.click("selection")
      driver.send_message("Tell me about this boat.")
      driver.wait("new")
      question = driver.frame.accessibility.find! { |item| item.label == "Tell me about this boat." }.bounds
      chip = driver.bounds("attachment")
      chip.y.should be >= question.y + question.height + 8
      chip.width.should be < question.width - 35
      editor.select_node(nil)
      editor.set_mode("assets")
      driver.pointer_click(driver.node("attachment"))
      editor.mode.should eq("scenes")
      editor.selection.should eq("boat")
    end
  end

  it "keeps more than one attachment inline and inserts a reference at the caret" do
    sidebar(project: true) do |driver, root|
      driver.editor.select_node("boat")
      driver.click("selection")
      driver.editor.open_code_file(File.join(root, "pilot.cr")).should be_true
      driver.click("file")
      driver.frame.find(test_id: "agent:draft-attachment").size.should eq(2)
      driver.prompt.replace_all("Compare ")
      driver.click("insert-reference-1")
      driver.prompt.text.should eq("Compare [Entity · Boat](#1)")
      driver.click("send")
      driver.wait("new")
      chips = driver.frame.accessibility.select { |entry| entry.test_id == "agent:attachment" }
      chips.size.should eq(2)
      chips.first.bounds.y.should eq(chips.last.bounds.y)
      driver.frame.find(label: "Compare Entity · Boat").first[UI::RichCaption].label.spans.last.style.link.should eq("#1")
    end
  end

  it "restores an exact unsaved code selection and refuses changed contents at the same offsets" do
    sidebar do |driver, root|
      editor = driver.editor
      editor.open_code_file(File.join(root, "pilot.cr"))
      buffer = editor.code_pane.active_buffer || fail("No active file")
      buffer.insert("海 ")
      buffer.select(4, 8)
      driver.click("selection")
      driver.send_message("Meaning?")
      driver.wait("new")
      buffer.set_cursor(0)
      editor.set_mode("scenes")
      driver.click("attachment")
      editor.mode.should eq("code")
      buffer.selected_text.should eq("wave")
      buffer.insert("boat")
      editor.set_mode("scenes")
      driver.click("attachment")
      editor.mode.should eq("scenes")
      buffer.selected_text.should be_nil
      driver.node("reference-error")
    end
  end

  it "releases older idle Plan connections and keeps a live queued turn running" do
    sidebar(kind: "history", list: true) do |driver, root|
      driver.click("new")
      driver.send_message("hold")
      driver.wait("reply")
      driver.send_message("next")
      driver.click("back")
      4.times do |index|
        driver.click("new")
        driver.send_message("Check the hull #{index}")
        driver.wait("new")
        driver.prompt.replace_all("draft #{index}")
        driver.click("back")
      end
      driver.click("conversation-4")
      driver.node("queued-0")[UI::Semantics].label.should eq("next")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("Working on it")
      driver.click("stop")
      driver.click("back")
      driver.click("conversation-1")
      driver.wait("new")
      File.exists?(File.join(root, "loaded")).should be_false
      driver.click("back")
      driver.click("conversation-4")
      driver.wait("new")
      File.exists?(File.join(root, "loaded")).should be_true
      driver.prompt.text.should eq("draft 0")
    end
  end

  it "reopens a saved chat in Plan with its own adapter, without launching anything from the list" do
    previous = ENV["XDG_CONFIG_HOME"]?
    config = File.tempname("workshop-chats[1]")
    ENV["XDG_CONFIG_HOME"] = config
    sidebar(kind: "history", project: true) do |driver, root|
      driver.choose_mode("Build")
      driver.editor.select_node("boat")
      driver.click("selection")
      driver.send_message("Check the hull")
      driver.wait("new")
      driver.prompt.replace_all("private unsent draft")
      driver.click("back")
      marker = File.join(root, "agent-started")
      File.delete(marker)
      WorkshopFixture.open(project: true, existing: root) do |second, _|
        other = SidebarDriver.new(second)
        other.click("toggle")
        other.node("conversation-0")[UI::Semantics].label.to_s.should contain("Check the hull")
        File.exists?(marker).should be_false
        other.click("conversation-0")
        other.wait("new")
        File.read(File.join(root, "loaded")).should eq("first")
        other.prompt.text.should be_empty
        other.node("mode")[UI::Semantics].label.to_s.should contain("Plan")
        replay = other.frame.find(label: "Replay complete").first
        replay[UI::RichCaption].label.spans.first.style.bold?.should be_true
        other.frame.find(label: "Check the hull").should_not be_empty
        other.node("attachment")[UI::Semantics].label.should eq("Attached Entity · Boat")
        other.frame.accessibility.map(&.label).join.should_not contain("garnet://workshop/")
        other.frame.accessibility.map(&.label).join.should_not contain("raw attachment text")
        other.frame.accessibility.map(&.label).join.should_not contain("Previous operation")
        other.frame.accessibility.map(&.label).join.should_not contain("Never bypass client permissions")
        other.send_message("continue")
        other.wait("new")
        other.node("reply")[UI::Semantics].label.to_s.should contain("plan/1: bash=false")
        other.click("settings")
        other.click("forget-chat")
        other.click("back")
        other.node("reply")
      end
      WorkshopFixture.open(project: true) do |second, _|
        other = SidebarDriver.new(second)
        other.click("toggle")
        other.node("empty")
      end
      saved = File.read(ChatIndexFixture.only_file(config))
      saved.should contain("Check the hull")
      saved.should_not contain("private unsent draft")
      saved.should_not contain("boat")
      saved.should_not contain("bash=")
      saved.should_not contain(Process.executable_path || fail("missing executable"))
      driver.click("conversation-0")
      driver.click("settings")
      driver.click("forget-chat")
      driver.click("confirm-forget")
      driver.node("empty")
      WorkshopFixture.open(project: true, existing: root) do |second, _|
        other = SidebarDriver.new(second)
        other.click("toggle")
        other.node("empty")
      end
    end
  ensure
    ENV["XDG_CONFIG_HOME"] = previous
    FileUtils.rm_rf(config) if config
  end

  it "keeps the original plan in the list after switching to Build" do
    sidebar do |driver, _|
      driver.send_message("Design an island")
      driver.wait("new")
      driver.prompt.replace_all("Build it")
      driver.choose_mode("Build")
      driver.node("last-plan")
      driver.prompt.text.should eq("Build it")
      driver.click("back")
      driver.node("conversation-0")[UI::Semantics].label.to_s.should contain("Build it")
      driver.click("conversation-1")
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Plan")
      driver.prompt.text.should be_empty
      driver.node("reply")[UI::Semantics].label.to_s.should contain("Reply plan/1")
    end
  end

  it "keeps a warning in view while a background YOLO chat is running" do
    sidebar do |driver, _|
      driver.choose_mode("YOLO")
      driver.click("enable-yolo")
      driver.send_message("hold")
      driver.wait("reply")
      driver.click("back")
      driver.node("conversation-0")[UI::Semantics].label.to_s.should contain("YOLO")
      driver.click("new")
      driver.node("background-yolo")[UI::Semantics].label.to_s.should contain("YOLO")
      driver.prompt.replace_all("draft")
      driver.click("back")
      driver.click("conversation-1")
      driver.click("stop")
      driver.click("back")
      driver.click("conversation-1")
      driver.frame.find(test_id: "agent:background-yolo").should be_empty
      driver.prompt.text.should eq("draft")
    end
  end

  it "starts with conversations, slides a chat over them and goes back without a blank entry" do
    sidebar(list: true) do |driver, _|
      driver.node("conversations")[UI::Semantics].label.should eq("Conversations")
      driver.node("empty")
      driver.frame.find(test_id: "agent:prompt").should be_empty
      driver.click("new")
      partial = driver.frame(60.milliseconds)
      partial.find(test_id: "agent:conversations").size.should eq(1)
      edge = partial.box(partial.find(test_id: "agent:chat").first).x
      edge.should be > 0
      edge.should be < 384
      driver.frame.find(test_id: "agent:conversations").should be_empty
      driver.bounds("back").x.should be_close(driver.bounds("prompt").x, 1_f32)
      driver.bounds("back").y.should be < driver.bounds("prompt").y
      parent = driver.node("chat").parent || fail("missing sidebar parent")
      parent[UI::Retained]?.should be_nil
      driver.focused.should eq("agent:prompt")
      driver.pointer_click(driver.node("back"))
      partial = driver.frame(70.milliseconds)
      partial.box(partial.find(test_id: "agent:chat").first).x.should be > 0
      driver.node("empty")
      driver.frame.find(test_id: "agent:prompt").should be_empty
      driver.frame.find(test_id: "agent:conversation-0").should be_empty
    end
  end

  it "keeps separate conversations, permissions, models, unsent drafts and attachments" do
    sidebar(kind: "choices", list: true) do |driver, _|
      driver.click("new")
      driver.choose_mode("Build")
      driver.choose("model", "High Tide")
      driver.send_message("Check the sails")
      driver.wait("new")
      driver.prompt.replace_all("Only change the mast")
      driver.editor.select_node("boat")
      driver.click("selection")
      driver.click("back")
      driver.node("conversation-0")[UI::Semantics].label.to_s.should contain("Check the sails")
      driver.click("new")
      driver.prompt.text.should be_empty
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Plan")
      driver.frame.find(test_id: "agent:remove").should be_empty
      driver.send_message("Inspect the dock")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("plan/1")
      driver.click("back")
      driver.node("conversation-0")[UI::Semantics].label.to_s.should contain("Inspect the dock")
      driver.click("conversation-1")
      driver.prompt.text.should eq("Only change the mast")
      driver.node("remove")
      driver.node("reply")[UI::Semantics].label.should eq("Reply default/1 tide normal")
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Build")
      driver.node("model")[UI::Semantics].label.to_s.should contain("High Tide")
      driver.click("send")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.should eq("Reply default/2 tide normal")
    end
  end

  it "keeps a draft-only conversation and opens a fresh chat for a palette attachment from the list" do
    sidebar do |driver, _|
      driver.prompt.replace_all("A draft")
      driver.click("back")
      driver.node("conversation-0")[UI::Semantics].label.to_s.should contain("A draft")
      driver.editor.select_node("boat")
      driver.editor.run_command("workspace.agent_selection").should be_true
      driver.node("remove")
      driver.prompt.text.should be_empty
      driver.click("back")
      driver.click("conversation-1")
      driver.prompt.text.should eq("A draft")
      driver.frame.find(test_id: "agent:remove").should be_empty
    end
  end

  it "lets a background conversation work, queue and steer independently" do
    sidebar do |driver, root|
      driver.send_message("hold")
      driver.wait("reply")
      driver.send_message("queued turn")
      driver.click("back")
      driver.node("conversation-0")[UI::Semantics].label.to_s.should contain("1 queued")
      driver.click("new")
      driver.send_message("another topic")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("plan/1")
      File.exists?(File.join(root, "cancelled")).should be_false
      driver.click("back")
      driver.click("conversation-1")
      driver.node("queued-0")[UI::Semantics].label.should eq("queued turn")
      driver.click("steer-0")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("plan/2")
    end
  end

  it "keeps a pending approval in the right thread, even after visiting another chat" do
    sidebar do |driver, root|
      driver.choose_mode("Build")
      driver.send_message("edit")
      driver.wait("allow-once")
      driver.click("back")
      driver.node("conversation-0")[UI::Semantics].label.to_s.should contain("Approval needed")
      driver.click("new")
      driver.prompt.replace_all("other draft")
      driver.frame.find(test_id: "agent:allow-once").should be_empty
      driver.node("background-review")[UI::Semantics].label.to_s.should contain("Approval needed")
      driver.click("back")
      driver.click("conversation-1")
      driver.click("deny")
      driver.wait("reply")
      File.read(File.join(root, "pilot.cr")).should eq("wave\n")
      driver.click("back")
      driver.click("conversation-1")
      driver.prompt.text.should eq("other draft")
      driver.frame.find(test_id: "agent:background-review").should be_empty
    end
  end

  it "revokes session grants in other conversations for the same adapter" do
    sidebar do |driver, root|
      driver.choose_mode("Build")
      driver.send_message("edit")
      driver.wait("allow-session")
      driver.click("allow-session")
      driver.wait("new")
      path = File.join(root, "pilot.cr")
      File.read(path).should eq("swell\n")
      # The same grant must work before revoke. Edit through the agent
      # so its stale-file check doesn't reject the subsequent request.
      driver.send_message("undo edit")
      driver.wait("new")
      File.read(path).should eq("wave\n")
      driver.click("new")
      driver.click("settings")
      driver.click("revoke")
      driver.click("back")
      driver.click("back")
      driver.click("conversation-0")
      driver.send_message("edit")
      driver.wait("allow-once")
      driver.click("deny")
      driver.wait("new")
      File.read(path).should eq("wave\n")
    end
  end

  it "shows the active defaults and keeps the next model reachable by keyboard when the menu scrolls" do
    sidebar(kind: "choices") do |driver, _|
      driver.open_picker("model", "Coral Reef")
      driver.choose_next(18)
      driver.wait("new")
      driver.node("model")[UI::Semantics].label.to_s.should contain("Extra 15")
      driver.choose("model", "Agent Default")
      driver.node("model")[UI::Semantics].label.to_s.should contain("Coral Reef")
      driver.node("reasoning")[UI::Semantics].label.to_s.should contain("Normal")
      driver.open_picker("model", "Agent Default")[UI::Current]?.should_not be_nil
    end
  end

  it "reflects an updated model and reasoning menu pushed by the adapter" do
    sidebar(kind: "choices") do |driver, _|
      driver.send_message("update settings")
      driver.wait("new")
      driver.node("model")[UI::Semantics].label.to_s.should contain("High Tide")
      driver.node("reasoning")[UI::Semantics].label.to_s.should contain("Extra high")
      driver.choose("reasoning", "Normal")
      driver.send_message("next")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.should eq("Reply plan/2 tide normal")
    end
  end

  it "does not steal the draft's focus when discovery finishes after typing resumes" do
    sidebar(kind: "choices") do |driver, _|
      driver.click("model")
      driver.pointer_click(driver.node("prompt"))
      driver.type_text("keep typing")
      driver.wait("new")
      driver.frame.find(role: :menu_item).should be_empty
      driver.type_text(" here")
      driver.prompt.text.should eq("keep typing here")
      driver.node("model")[UI::Semantics].label.to_s.should contain("Coral Reef")
    end
  end

  it "waits for configuration to finish and runs each queued message with the confirmed settings" do
    sidebar(kind: "choices") do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.pointer_click(driver.open_picker("model", "High Tide"))
      driver.node("send")[UI::Semantics].label.should eq("Queue")
      driver.send_message("one")
      driver.send_message("two")
      driver.wait("new")
      File.read_lines(log).map { |entry| JSON.parse(entry)["question"].as_s }.should eq(%w[one two])
      driver.node("reply")[UI::Semantics].label.should eq("Reply plan/2 tide normal")
      driver.frame.find(role: :menu_item).should be_empty
    end
  end

  it "keeps the draft and attachment when selecting a session-only model" do
    sidebar(kind: "legacy") do |driver, _|
      driver.prompt.replace_all("draft")
      driver.editor.select_node("boat")
      driver.click("selection")
      driver.choose("model", "High Tide")
      driver.node("model")[UI::Semantics].label.to_s.should contain("High Tide")
      driver.prompt.text.should eq("draft")
      driver.node("remove")
      driver.click("send")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.should eq("Reply plan/1 tide normal")
      driver.choose("model", "Agent Default")
      driver.send_message("check")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.should eq("Reply plan/1 reef normal")
    end
  end

  it "scrolls past the first page of advertised models and dismisses the menu on collapse" do
    sidebar(kind: "choices") do |driver, _|
      driver.width = 950_f32
      driver.height = 560_f32
      item = driver.open_picker("model", "Coral Reef")
      driver.frame.find(role: :menu_item, label: "Extra 15").should be_empty
      driver.scroll_menu(item)
      driver.pointer_click(driver.frame.find(role: :menu_item, label: "Extra 15").first)
      driver.wait("new")
      driver.node("model")[UI::Semantics].label.to_s.should contain("Extra 15")
      driver.click("reasoning")
      driver.editor.run_command("workspace.agent")
      driver.editor.run_command("workspace.agent")
      driver.frame.find(role: :menu_item).should be_empty
    end
  end

  {% unless flag?(:win32) %}
    it "switches installed ACP adapters without sending the draft or reusing another adapter's selection" do
      previous = ENV["HOME"]?
      path = ENV["PATH"]?
      home = File.tempname("acp-home")
      ENV["HOME"] = home
      ENV["PATH"] = "/usr/bin:/bin"
      install = File.join(home, ".npm", "_npx", "1234567890abcdef")
      package = "@agentclientprotocol/codex-acp"
      folder = File.join(install, "node_modules", package, "dist")
      bin = File.join(install, "node_modules", ".bin")
      Dir.mkdir_p(folder)
      Dir.mkdir_p(bin)
      File.write(File.join(install, "package.json"), {_npx: {packages: [package]}}.to_json)
      File.write(File.join(folder, "index.js"), "#!/bin/sh\nexit 1\n")
      File.chmod(File.join(folder, "index.js"), 0o755)
      File.symlink("../#{package}/dist/index.js", File.join(bin, "codex-acp"))
      sidebar(kind: "choices", project: true) do |driver, root|
        driver.choose("model", "High Tide")
        driver.prompt.replace_all("keep this")
        driver.choose("acp", "Codex")
        driver.prompt.text.should eq("keep this")
        driver.node("acp")[UI::Semantics].label.to_s.should contain("Codex")
        driver.node("model")[UI::Semantics].label.to_s.should_not contain("High Tide")
        driver.choose("acp", File.basename(Process.executable_path.not_nil!))
        driver.send_message("check")
        driver.wait("new")
        driver.node("reply")[UI::Semantics].label.should eq("Reply plan/1 tide normal")
        settings = File.read(File.join(root, ".garnet", "settings.json"))
        settings.should_not contain(Process.executable_path.not_nil!)
        settings.should_not contain(home)
      end
    ensure
      ENV["HOME"] = previous
      ENV["PATH"] = path
      FileUtils.rm_rf(home) if home
    end
  {% end %}

  it "discovers ACP models on demand and applies dependent reasoning options without sending the draft" do
    sidebar(kind: "choices") do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.width = 950_f32
      driver.height = 560_f32
      driver.prompt.replace_all("draft")
      driver.editor.select_node("boat")
      driver.click("selection")
      prompt = driver.bounds("prompt")
      %w[acp model reasoning mode send].each do |id|
        rect = driver.bounds(id)
        rect.y.should be >= prompt.y + prompt.height
        (rect.y + rect.height).should be <= driver.height
        (rect.x + rect.width).should be <= driver.width
      end
      driver.open_picker("reasoning", "Normal")
      driver.frame.find(role: :menu_item, label: "Extra high").should be_empty
      driver.dismiss
      driver.choose("model", "High Tide")
      driver.node("model")[UI::Semantics].label.to_s.should contain("High Tide")
      driver.choose("reasoning", "Extra high")
      driver.node("reasoning")[UI::Semantics].label.to_s.should contain("Extra high")
      driver.prompt.text.should eq("draft")
      driver.node("remove")
      File.read(log).should be_empty
      driver.click("send")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.should eq("Reply plan/1 tide max")
      driver.choose("model", "Agent Default")
      driver.open_picker("reasoning", "Normal")
      driver.frame.find(role: :menu_item, label: "Extra high").should be_empty
      driver.dismiss
      driver.send_message("continue")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.should eq("Reply plan/2 reef normal")
    end
  end

  it "lets the user return to adapter defaults and keeps the selected model across permission changes" do
    sidebar(kind: "choices") do |driver, _|
      driver.choose("model", "High Tide")
      driver.choose("reasoning", "Extra high")
      driver.choose_mode("Build")
      driver.send_message("first")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.should eq("Reply default/1 tide max")
      driver.choose("reasoning", "Agent Default")
      driver.send_message("next")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.should eq("Reply default/2 tide normal")
    end
  end

  it "offers the adapter default when the current ACP agent has no selectable options" do
    sidebar do |driver, _|
      driver.choose("model", "Agent Default")
      driver.choose("reasoning", "Agent Default")
      driver.send_message("go")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("plan/1")
    end
  end

  it "keeps the form available during review and sends queued drafts and their snapshots in order" do
    sidebar do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.width = 1080_f32
      driver.height = 680_f32
      driver.choose_mode("Build")
      driver.send_message("edit")
      driver.type_text("inspect the ship")
      driver.prompt.select(12, 16)
      driver.wait("allow-once")
      driver.type_text("boat")
      driver.prompt.text.should eq("inspect the boat")
      driver.node("send")[UI::Semantics].label.should eq("Queue")
      prompt = driver.node("prompt")
      driver.editor.select_node("boat")
      driver.click("selection")
      driver.click("send")
      driver.editor.set_mode("code")
      buffer = driver.editor.code_pane.open_file(File.join(root, "pilot.cr")).as(Garnet::CodeEditor::CodeBuffer)
      buffer.select(0, 4)
      driver.click("selection")
      driver.send_message("inspect the code")
      driver.node("queued-1")[UI::Semantics].label.should eq("inspect the code")
      driver.node("queued-attachment-1")[UI::Semantics].label.should eq("Attached Selection · pilot.cr")
      buffer.insert("changed")
      driver.height = 560_f32
      driver.click("file")
      driver.prompt.replace_all("still typing")
      File.read_lines(log).size.should eq(1)
      driver.bounds("detail").height.should be >= 60_f32
      %w[detail allow-once allow-always allow-session deny prompt send steer-0 steer-1].each do |id|
        rect = driver.bounds(id)
        rect.height.should be > 0
        (rect.y + rect.height).should be <= driver.height
      end
      driver.click("deny")
      driver.wait("new")
      driver.node("prompt").should eq(prompt)
      driver.node("remove")
      driver.prompt.text.should eq("still typing")
      turns = File.read_lines(log).map { |line| JSON.parse(line) }
      turns.map(&.["question"].as_s).should eq(["edit", "inspect the boat", "inspect the code"])
      JSON.parse(turns[1]["blocks"][1]["resource"]["text"].as_s)["entities"][0]["id"].should eq("boat")
      turns[2]["blocks"][1]["resource"]["text"].should eq("wave")
      driver.frame.find(test_id: "agent:steer-0").should be_empty
    end
  end

  it "steers a streaming turn in the same conversation ahead of earlier follow-ups" do
    sidebar do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.send_message("hold")
      driver.wait("reply")
      driver.send_message("later")
      driver.send_message("change direction")
      driver.send_message("remove me")
      driver.click("unqueue-2")
      driver.prompt.replace_all("next draft")
      driver.click("steer-1")
      driver.wait("new")
      turns = File.read_lines(log).map { |line| JSON.parse(line) }
      turns.map(&.["question"].as_s).should eq(["hold", "change direction", "later"])
      turns.map(&.["turn"].as_i).should eq([1, 2, 3])
      File.read(File.join(root, "cancelled")).should eq("yes")
      driver.prompt.text.should eq("next draft")
      labels = driver.frame.accessibility.map(&.label).join(" ")
      labels.should contain("Working on it")
      labels.should_not contain("late chunk")
    end
  end

  it "steers past an approval without granting the operation" do
    sidebar do |driver, root|
      driver.choose_mode("Build")
      driver.send_message("cancel")
      driver.wait("allow-once")
      driver.send_message("explain it first")
      driver.click("steer-0")
      driver.wait("new")
      File.read(File.join(root, "outcome")).should eq("cancelled")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("default/2")
      driver.frame.find(test_id: "agent:allow-once").should be_empty
    end
  end

  it "can steer from a scrolled queue while retaining other identical messages and the current caret" do
    sidebar do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.send_message("hold")
      driver.wait("reply")
      %w[later priority priority last].each { |text| driver.send_message(text) }
      driver.scroll_queue_up("steer-3")
      driver.pointer_click(driver.node("steer-1"))
      driver.pointer_click(driver.node("prompt"))
      driver.type_text("go north")
      driver.prompt.select(3, 8)
      driver.wait("new")
      driver.type_text("east")
      driver.prompt.text.should eq("go east")
      turns = File.read_lines(log).map { |line| JSON.parse(line)["question"].as_s }
      turns.should eq(%w[hold priority later priority last])
    end
  end

  it "keeps long follow-ups usable with a pointer in a short window across view changes" do
    sidebar do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.width = 950_f32
      driver.height = 560_f32
      driver.send_message("hold")
      driver.wait("reply")
      original = driver.node("prompt")
      driver.send_message("first " * 512)
      driver.send_message("second " * 512)
      driver.editor.set_mode("code")
      driver.editor.code_pane.open_file(File.join(root, "pilot.cr"))
      driver.click("file")
      driver.prompt.replace_all("keep drafting")
      driver.click("toggle")
      driver.click("toggle")
      driver.node("prompt").should eq(original)
      driver.node("mode")[UI::Style].enabled?.should be_false
      %w[acp model reasoning].each { |id| driver.node(id)[UI::Style].enabled?.should be_false }
      %w[queued-0 queued-1 unqueue-0 steer-0 steer-1 unqueue-1 file prompt send mode remove].each do |id|
        rect = driver.bounds(id)
        rect.width.should be > 10
        rect.height.should be > 10
        (rect.y + rect.height).should be <= driver.height
        (rect.x + rect.width).should be <= driver.width
      end
      driver.pointer_click(driver.node("unqueue-0"))
      driver.node("queued-0")[UI::Semantics].label.should eq("second " * 512)
      driver.pointer_click(driver.node("steer-0"))
      driver.wait("new")
      File.read_lines(log).map { |line| JSON.parse(line)["question"].as_s }.should eq(["hold", "second " * 512])
      driver.prompt.text.should eq("keep drafting")
      driver.node("remove")
      driver.node("mode")[UI::Style].enabled?.should be_true
    end
  end

  it "keeps an invalid queued attachment from interrupting a working agent" do
    sidebar do |driver, root|
      driver.send_message("hold")
      driver.wait("reply")
      path = File.join(root, "trip.gprof")
      Garnet::Profile::Session.new.write(path)
      driver.editor.set_mode("profiler")
      driver.editor.open_profile_session(path)
      driver.click("file")
      driver.send_message("inspect this recording")
      File.delete(path)
      driver.click("steer-0")
      driver.node("steer-0")
      driver.node("stop")
      driver.frame.accessibility.map(&.label).join(" ").should contain("no longer exists")
      driver.click("unqueue-0")
      driver.node("stop")
      File.exists?(File.join(root, "cancelled")).should be_false
    end
  end

  it "keeps drafting and advances the queue after a large multilingual response" do
    sidebar do |driver, _|
      driver.send_message("stream")
      driver.send_message("next")
      driver.type_text("more ideas")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("plan/2")
      driver.prompt.text.should eq("more ideas")
    end
  end

  it "pauses the queue on Stop and lets the user send a retained message explicitly" do
    sidebar do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.send_message("hold")
      driver.wait("reply")
      driver.send_message("later")
      driver.click("stop")
      driver.wait("new")
      driver.node("steer-0")
      File.read_lines(log).size.should eq(1)
      driver.click("steer-0")
      driver.wait("new")
      File.read_lines(log).map { |line| JSON.parse(line)["question"].as_s }.should eq(["hold", "later"])
    end
  end

  it "retains remaining messages on disconnect and clears them explicitly with New chat" do
    sidebar do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.send_message("hold")
      driver.wait("reply")
      driver.send_message("disconnect")
      driver.send_message("stay queued")
      driver.click("steer-0")
      driver.wait("error")
      driver.node("queued-0")[UI::Semantics].label.should eq("stay queued")
      File.read_lines(log).size.should eq(2)
      driver.click("new")
      driver.frame.find(test_id: "agent:steer-0").should be_empty
      driver.node("send")[UI::Semantics].label.should eq("Send")
    end
  end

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
      driver.wait("new")
      blocks = JSON.parse(driver.node("reply")[UI::Semantics].label.to_s.lchop("Reply ")).as_a
      blocks[1]["type"].should eq("resource_link")
      blocks[1]["uri"].as_s.should end_with("/.garnet/profiles/harbor%20trip.gprof")
      JSON.parse(blocks[2]["resource"]["text"].as_s)["frames"].should eq(0)
      expect_raises(ArgumentError) { Garnet::Editor::Agent::Files.new(root).read(path) }
    end
  end

  it "sends the selected profile span with the current draft's registration and implementation through ACP" do
    sidebar(project: true) do |driver, root|
      editor = driver.editor
      recorder = Garnet::Editor::Profiler::LiveProfileRecorder.new
      recorder.record_frame(interval_ms: 16.0, spans: [
        Garnet::Editor::Profiler::SpanInput.new("harbor.steer", "update", 0.5, 1.5),
      ])
      path = File.join(root, "voyage.gprof")
      recorder.to_session.write(path)
      editor.set_mode("profiler")
      mode = editor.plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
      mode.open_session(path).should be_true
      mode.select_frame(0)
      mode.refresh
      mode.select_timeline_item(Garnet::Editor::Profiler::TimelineSelection.new(:cpu, "0", "World",
        "harbor.steer", "update", 0.5, 1.5))
      file = File.join(root, "pilot.cr")
      draft = editor.code_pane.open_file(file).as(Garnet::CodeEditor::CodeBuffer)
      draft.insert(<<-CRYSTAL)
        world.schedule.add(:update, name: "harbor.steer") { |w, _| steer(w) }
        def steer(world)
          adjust_sails(world)
        end

        CRYSTAL
      blocks = driver.send_attachment("selection")
      blocks.map(&.["type"].as_s).should eq(%w[text resource text])
      context = JSON.parse(blocks[1]["resource"]["text"].as_s)
      context["span"]["name"].should eq("harbor.steer")
      context["source"]["matches"][0]["path"].should eq("pilot.cr")
      context["source"]["matches"][0]["draft"].as_bool.should be_true
      context["source"]["implementations"][0]["code"].as_s.should contain("adjust_sails(world)")
      driver.send_message("look up selected span")
      driver.wait("new")
      lookup = JSON.parse(driver.node("reply")[UI::Semantics].label.to_s.lchop("Reply "))
      lookup.should eq(context)
      blocks[0]["text"].as_s.should contain("get_profile_span_source")
      File.read(file).should eq("wave\n")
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

  it "sends UI widgets, graph nodes and shader text even when the tab stays on Materials" do
    sidebar(project: true) do |driver, _|
      editor = driver.editor
      editor.reveal_reference("garnet://ui/hud/play").should be_true
      driver.frame
      widget = driver.send_attachment("selection")
      JSON.parse(widget[1]["resource"]["text"].as_s)["id"].should eq("play")
      editor.reveal_reference("garnet://materials/water/out").should be_true
      driver.frame
      graph = driver.send_attachment("selection")
      JSON.parse(graph[1]["resource"]["text"].as_s)["nodes"][0]["id"].should eq("out")
      editor.reveal_reference("garnet://materials/foam").should be_true
      driver.frame
      mode = editor.plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
      buffer = mode.shader_code_pane.try(&.active_buffer) || fail "Missing shader editor"
      buffer.select(8, 0)
      shader = driver.send_attachment("selection")
      shader[1]["resource"]["text"].as_s.should eq(buffer.text.byte_slice(0, 8))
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
      inspector = UI::Widgets.sidebar_toggle(:right, "Inspector", collapsed: false)
      driver.editor.plugins.modes.each do |info|
        driver.editor.set_mode(info.id)
        [true, false].each do |open|
          frame = driver.frame
          toggle = frame.find(test_id: "toolbar:workspace.agent").first
          box = frame.accessibility.find! { |item| item.entity == toggle }.bounds
          (box.x + box.width).should be_close(driver.width - 6_f32, 1_f32)
          box.width.should eq(26_f32)
          box.height.should eq(26_f32)
          toggle[UI::DockToggle]?.should_not be_nil
          toggle[UI::Semantics].label.should eq(open ? "Collapse Agent" : "Expand Agent")
          UI::Widgets.update_sidebar_toggle(inspector, :right, "Inspector", collapsed: !open)
          icon = toggle[UI::Icon]
          icon.path.should_not eq(inspector[UI::Icon].path)
          icon.paint.should eq(open ? :primary : :muted)
          # The antenna stays visible. The face and eyes swap fill even in monochrome.
          icon.path.contains?(7.0, 1.5).should be_true
          icon.path.contains?(7.0, 9.0).should eq(open)
          icon.path.contains?(5.0, 9.0).should eq(!open)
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

  it "keeps the end of a long pasted message above the reply at different sidebar widths" do
    sidebar do |driver, _|
      driver.send_message("A long line of profiling data " * 600 + "end of input")
      driver.wait("new")
      [1440_f32, 1000_f32, 1440_f32].each do |width|
        driver.width = width
        transcript = driver.node("chat").children.find! { |node| node[UI::Scroll]? }
        transcript[UI::Scroll].position.offset = 1_000_000_f32
        frame = driver.frame
        tail = frame.accessibility.find { |node| node.label.try(&.ends_with?("end of input")) }
        last = tail || fail("The last lines were outside the scrollable transcript")
        reply = frame.accessibility.find! { |node| node.test_id == "agent:reply" }
        (last.bounds.y + last.bounds.height).should be < reply.bounds.y
      end
    end
  end

  it "displays an attachment separately from the prompt in a draft, a sent message and history" do
    sidebar do |driver, root|
      driver.editor.set_mode("code")
      buffer = driver.editor.code_pane.open_file(File.join(root, "pilot.cr")).as(Garnet::CodeEditor::CodeBuffer)
      buffer.select(0, 4)
      driver.click("selection")
      driver.node("draft-attachment")[UI::Semantics].label.should eq("Attached Selection · pilot.cr")
      driver.send_message("What does it do?")
      driver.wait("new")
      driver.frame.find(test_id: "agent:draft-attachment").should be_empty
      driver.node("attachment")[UI::Semantics].label.should eq("Attached Selection · pilot.cr")
      driver.frame.find(label: "What does it do?").size.should eq(1)
      driver.send_message("thanks")
      driver.wait("new")
      driver.frame.find(test_id: "agent:attachment").size.should eq(1)
      driver.frame.find(label: "You").size.should eq(2)
    end
  end

  it "renders Markdown in the active reply and earlier turns without changing the original message" do
    sidebar do |driver, _|
      driver.send_message("markdown")
      driver.wait("new")
      driver.node("reply")[UI::Semantics].label.to_s.should contain("**CPU** and `GPU`")
      current = driver.frame
      current.find(role: :table).size.should eq(1)
      current.find(role: :cell, label: "water").size.should eq(1)
      current.find(label: "Timing").first[UI::RichCaption].label.spans.first.style.bold?.should be_true
      current.find(label: "CPU and GPU").first[UI::RichCaption].label.spans.first.style.bold?.should be_true
      code = current.find(label: "class Boat\nend").first[UI::RichCaption].label
      code.spans.first.style.color.should eq(driver.editor.code_pane.editor.theme.color_for("keyword"))
      driver.send_message("next")
      driver.wait("new")
      driver.frame.find(role: :table).size.should eq(1)
      driver.frame.find(label: "class Boat\nend").size.should eq(1)
    end
  end

  it "sends on Enter and preserves both pasted and Shift+Enter line breaks" do
    sidebar do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.type_text("one\ntwo")
      driver.press_enter(shift: true)
      driver.type_text("three")
      driver.prompt.text.should eq("one\ntwo\nthree")
      File.read(log).should be_empty
      driver.press_enter
      driver.prompt.text.should be_empty
      driver.wait("new")
      driver.focused.should eq("agent:prompt")
      driver.press_enter
      driver.frame.find(test_id: "agent:error").should be_empty
      File.read_lines(log).map { |line| JSON.parse(line)["question"].as_s }.should eq(["one\ntwo\nthree"])
    end
  end

  it "queues Enter while a reply streams and keeps the draft editable with Shift+Enter" do
    sidebar do |driver, root|
      log = File.join(root, "record-prompts")
      File.write(log, "")
      driver.send_message("hold")
      driver.wait("reply")
      driver.type_text("go west")
      driver.prompt.select(2, 3)
      driver.press_enter(shift: true)
      driver.prompt.text.should eq("go\nwest")
      driver.press_enter
      driver.node("queued-0")[UI::Semantics].label.should eq("go\nwest")
      driver.focused.should eq("agent:prompt")
      driver.press_enter
      driver.frame.find(test_id: "agent:queued-1").should be_empty
      driver.click("steer-0")
      driver.wait("new")
      File.read_lines(log).map { |line| JSON.parse(line)["question"].as_s }.should eq(["hold", "go\nwest"])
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

  it "keeps the scene inspector inside the app when opening the agent with saved proportional docks" do
    sidebar do |driver, _|
      driver.width = 1800_f32
      driver.click("toggle")
      editor = driver.editor
      editor.set_mode("scenes")
      editor.docks.restore(UI::DockSplitState.new(
        UI::DockStackState.new([:hierarchy], :hierarchy),
        UI::DockSplitState.new(
          UI::DockSplitState.new(
            UI::DockStackState.new([:scene, :game], :scene),
            UI::DockStackState.new([:palette, :project, :console, :diagnostics, :runtime], :palette, collapsed: true),
            0.86_f32, vertical: true),
          UI::DockStackState.new([:inspector], :inspector), 0.775_f32),
        0.114_f32))
      driver.frame.find(test_id: "toggle:inspector").size.should eq(1)
      driver.click("toggle")
      [1800_f32, 1440_f32, 1200_f32, 1800_f32].each do |width|
        driver.width = width
        current = driver.frame
        panel = current.elements.find! { |e| e[1] == "agent:sidebar" }.last
        toggle = current.accessibility.find { |node| node.test_id == "toggle:inspector" } || fail("Inspector was clipped at #{width}")
        (toggle.bounds.x + toggle.bounds.width).should be_close(panel.x - 9, 1)
      end
    end
  end

  it "reserves a separate column in all modes, preserving the Plan draft when hidden" do
    sidebar do |driver, _|
      driver.node("mode")[UI::Semantics].label.to_s.should contain("Plan")
      driver.prompt.replace_all("Check this draft")
      driver.editor.plugins.modes.each do |info|
        driver.editor.set_mode(info.id)
        [1440_f32, 1080_f32, 1800_f32].each do |width|
          driver.width = width
          current = driver.frame
          panel = current.elements.find! { |e| e[1] == "agent:sidebar" }.last
          mode = current.elements.find! { |e| e[1] == "mode:#{info.id}" }.first
          # Frame#elements clips visible bounds. Check the underlying flex
          # boxes too, so a cropped full-width mode can't pass the test.
          current.box(mode).width.should be_close(panel.x - 6, 1)
          (panel.x + panel.width).should be_close(width, 1)
          panel.width.should be > 260_f32
        end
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
