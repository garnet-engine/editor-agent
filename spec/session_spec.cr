require "./spec_helper"
require "./fixtures/workshop"
require "../src/garnet-editor-agent/session"

private alias A = Garnet::Editor::Agent

module SessionFixture
  def self.profile(kind = "regular")
    A::Adapter.new("Test", Process.executable_path || raise("no test executable"), ["--garnet-agent-fixture", kind])
  end

  def self.pump(session : A::Session, &condition : -> Bool)
    deadline = Time.instant + 8.seconds
    until condition.call
      session.poll
      raise "Session timed out: #{session.status}" if Time.instant > deadline
      sleep 2.milliseconds
    end
  end
end

describe A::Session do
  it "keeps the entity link and small fields when terrain data would overwhelm the prompt" do
    WorkshopFixture.open do |_, root|
      files = A::Files.new(root)
      target = "garnet://scenes/main/island"
      text = {scene: "main", revision: 42, selection: ["island"], entities: [
        {id: "island", name: "Island", components: {"garnet.transform3d" => {x: 17},
                                                    "garnet.terrain3d" => {heights: "x" * 131305, atlas_asset: "beach"}}},
      ]}.to_json
      original = A::Attachment.new("Entity · Island", text, target: target)
      summary = A::Session.checked_attachment(original, files, nil)
      summary.name.should contain("Summary")
      summary.target.should eq(target)
      summary.text.bytesize.should be < 65536
      data = JSON.parse(summary.text)
      data["selection"].should eq(["island"])
      data["revision"].should eq(42)
      components = data["entities"][0]["components"]
      components["garnet.transform3d"]["x"].should eq(17)
      components["garnet.terrain3d"]["atlas_asset"].should eq("beach")
      components["garnet.terrain3d"]["heights"]?.should be_nil
      data["omitted_fields"][0]["entity"].should eq("island")
      data["omitted_fields"][0]["component"].should eq("garnet.terrain3d")
      data["omitted_fields"][0]["field"].should eq("heights")
      A::Session.checked_attachment(summary, files, nil).should eq(summary)
      expect_raises(ArgumentError, /64 KiB/) do
        A::Session.checked_attachment(original.copy_with(target: "garnet://code/terrain.json"), files, nil)
      end
    end
  end

  it "applies the snapshot byte limit across the entire turn and allows six references" do
    items = A::Attachments.new
    6.times { |i| items[i + 1] = A::Attachment.new("file #{i}", i.zero? ? "x" * 65_531 : "a") }
    A::Session.check_limit(items)
    items[7] = A::Attachment.new("extra", "")
    expect_raises(ArgumentError, /6 attachments/) { A::Session.check_limit(items) }
    items.delete(7)
    items[6] = A::Attachment.new("last", "海")
    expect_raises(ArgumentError, /64 KiB/) { A::Session.check_limit(items) }
  end

  it "keeps reference numbers and the question across embedded and text-only adapters" do
    WorkshopFixture.open do |editor, _|
      ["regular", "text"].each do |kind|
        session = A::Session.new(editor, SessionFixture.profile(kind), :plan)
        session.submit("attachment blocks", {
          1 => A::Attachment.new("Entity · Boat", "boat", target: "garnet://scenes/main/boat"),
          3 => A::Attachment.new("pilot.cr", "海", target: "garnet://code/pilot.cr"),
        })
        SessionFixture.pump(session) { !session.busy? }
        session.error.should be_nil
        blocks = JSON.parse(session.reply.lchop("Reply ")).as_a
        blocks.size.should eq(4)
        blocks.first["text"].as_s.should contain("[label](#1)")
        blocks.last["text"].should eq("attachment blocks")
        replay = A::Replay.new
        blocks.each do |block|
          content = ACP::Protocol::SessionUpdateContent.from_json(block.to_json)
          replay.receive(ACP::Protocol::SessionUpdateData.new("user_message_chunk", content))
        end
        turn = replay.finish.first
        turn.references.map(&.number).should eq([1, 3])
        turn.references.map(&.target).should eq(["garnet://scenes/main/boat", "garnet://code/pilot.cr"])
        turn.prompt.should eq("attachment blocks")
      ensure
        session.try &.close
      end
    end
  end

  it "continues a loaded conversation even when a legacy model preference differs" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile("history"), :plan,
        preferences: A::Preferences.new("tide"), restore_id: "first")
      session.connect
      SessionFixture.pump(session) { !session.busy? }
      session.error.should be_nil
      session.take_history.try(&.last.reply).should eq("**Replay complete**")
      session.options.try(&.model).should eq("reef")
      session.preferences.model.should be_nil
      session.submit("continue")
      SessionFixture.pump(session) { !session.busy? }
      session.reply.should contain("plan/1: bash=false")
    ensure
      session.try &.close
    end
  end

  it "closes the session if the adapter changes permission mode while switching models" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile("choices"), :plan)
      session.connect
      SessionFixture.pump(session) { !session.busy? }
      session.configure(A::Preferences.new("other-14"))
      SessionFixture.pump(session) { !session.busy? }
      session.closed?.should be_true
      session.error.to_s.should contain("permission mode")
    ensure
      session.try &.close
    end
  end

  it "discards preferences no longer offered by the adapter" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile("choices"), :plan,
        preferences: A::Preferences.new("retired", "max"))
      session.submit("check")
      SessionFixture.pump(session) { !session.busy? }
      session.error.should be_nil
      session.reply.should eq("Reply plan/1 reef normal")
      session.preferences.should eq(A::Preferences.new)
    ensure
      session.try &.close
    end
  end

  it "disconnects safely when a running adapter sends malformed settings" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile("choices"), :plan)
      session.submit("invalid settings")
      SessionFixture.pump(session) { !session.busy? }
      session.closed?.should be_true
      session.error.to_s.should contain("invalid settings")
    ensure
      session.try &.close
    end
  end

  it "does not expose a permission setting under an ambiguous model or reasoning ID" do
    %w[model reasoning].each do |id|
      response = ACP::Protocol::SessionNewResult.new("one",
        config_options: [ACP::Protocol::SessionConfigOption.new(id, category: "mode", current_value: "plan")])
      expect_raises(ArgumentError, /permission/) { A::Options.new(response) }
    end
  end

  it "includes each linked file and its readable snapshot before the prompt" do
    WorkshopFixture.open do |editor, root|
      session = A::Session.new(editor, SessionFixture.profile, :plan)
      file = File.join(root, "test trip.gprof")
      File.write(file, "profile")
      session.submit("attachment blocks", A::Attachment.new("test trip.gprof", "selected recording", ["test trip.gprof"]))
      SessionFixture.pump(session) { !session.busy? }
      session.error.should be_nil
      blocks = JSON.parse(session.reply.lchop("Reply ")).as_a
      blocks.map(&.["type"].as_s).should eq(%w[text resource_link resource text])
      blocks[1]["name"].should eq("test trip.gprof")
      blocks[1]["uri"].should eq(Garnet::CodeEditor::LSP.uri_for(file))
      blocks[2]["resource"]["text"].should eq("selected recording")
      blocks.last["text"].should eq("attachment blocks")
    ensure
      session.try &.close
    end
  end

  it "keeps the resource link and sends a readable snapshot without embedded context" do
    WorkshopFixture.open do |editor, root|
      session = A::Session.new(editor, SessionFixture.profile("text"), :plan)
      source = File.join(root, "sprite.png")
      File.write(source, Bytes[0xff, 0, 0xff])
      session.submit("attachment blocks", A::Attachment.new("sprite.png", "sprite metadata", [source]))
      SessionFixture.pump(session) { !session.busy? }
      session.error.should be_nil
      blocks = JSON.parse(session.reply.lchop("Reply ")).as_a
      blocks.map(&.["type"].as_s).should eq(%w[text resource_link text text])
      blocks[1]["uri"].as_s.should end_with("/sprite.png")
      text = blocks[2]["text"].as_s
      text.should contain("sprite metadata")
      replay = A::Replay.new
      flattened = ACP::Protocol::SessionUpdateContent.new("text", text + blocks.last["text"].as_s)
      replay.receive(ACP::Protocol::SessionUpdateData.new("user_message_chunk", flattened))
      turn = replay.finish.first
      turn.prompt.should eq("attachment blocks")
      turn.attachment.should eq("sprite.png")
      turn.references.first.target.should be_nil
    ensure
      session.try &.close
    end
  end

  it "updates tool status by ID and keeps a large streamed response valid and attachable" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile, A::Mode::Plan)
      session.submit("stream")
      SessionFixture.pump(session) { !session.busy? }
      session.error.should be_nil
      session.events.should eq(["Read pilot.cr · completed"])
      session.reply.bytesize.should be <= A::Session::MAX_REPLY
      session.reply.valid_encoding?.should be_true
      session.reply.should end_with("[Response truncated]")
    ensure
      session.try &.close
    end
  end

  it "selects Plan when the adapter advertises only configuration options" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile("config"), A::Mode::Plan)
      session.submit("check")
      SessionFixture.pump(session) { !session.busy? }
      session.error.should be_nil
      session.reply.should eq("Reply plan/1: bash=false")
    ensure
      session.try &.close
    end
  end

  it "also serves the restricted Workshop tools through ACP's stdio fallback" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile("stdio"), A::Mode::Plan)
      session.submit("first")
      SessionFixture.pump(session) { !session.busy? }
      session.error.should be_nil
      session.reply.should eq("Reply plan/1: bash=false")
    ensure
      session.try &.close
    end
  end

  it "times out a silent adapter and remains safe to close twice" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile("silent"), A::Mode::Plan, timeout: 100.milliseconds)
      session.submit("no answer")
      SessionFixture.pump(session) { !session.busy? }
      session.closed?.should be_true
      session.error.should_not be_nil
      session.close
      session.close
    end
  end

  it "stops when an adapter switches out of the selected mode" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile, A::Mode::Plan)
      session.submit("drift")
      SessionFixture.pump(session) { !session.busy? }
      session.error.to_s.should contain("permission mode")
      session.closed?.should be_true
      session.reply.should be_empty
    ensure
      session.try &.close
    end
  end

  it "negotiates Plan and serves filtered HTTP tools over a persistent connection" do
    WorkshopFixture.open do |editor, root|
      session = A::Session.new(editor, SessionFixture.profile, A::Mode::Plan)
      begin
        session.submit("first", A::Attachment.new("pilot.cr", "unsaved"))
        SessionFixture.pump(session) { !session.busy? }
        session.error.should be_nil
        session.reply.should eq("Reply plan/1: bash=false unsaved")
        session.submit("second")
        SessionFixture.pump(session) { !session.busy? }
        session.reply.should eq("Reply plan/2: bash=false")
        File.read(File.join(root, "pilot.cr")).should eq("wave\n")
      ensure
        session.close
      end
    end
  end

  it "applies a reviewed HTTP edit to an unsaved buffer and ignores diff notifications as writes" do
    WorkshopFixture.open do |editor, root|
      path = File.join(root, "pilot.cr")
      draft = editor.code_pane.open_file(path).as(Garnet::CodeEditor::CodeBuffer)
      draft.insert("unsaved ")
      session = A::Session.new(editor, SessionFixture.profile, A::Mode::Build)
      begin
        session.submit("edit")
        SessionFixture.pump(session) { !session.permissions.pending.nil? || !session.busy? }
        session.error.should be_nil
        session.permissions.pending.try(&.detail).should eq("pilot.cr\n@@ line 1 @@\n-unsaved wave\n+unsaved swell\n")
        draft.text.should eq("unsaved wave\n")
        session.permissions.resolve(:once)
        SessionFixture.pump(session) { !session.busy? }
        session.error.should be_nil
        draft.text.should eq("unsaved swell\n")
        File.read(path).should eq("wave\n")
        draft.undo.should be_true
        draft.text.should eq("unsaved wave\n")
      ensure
        session.close
      end
    end
  end

  it "handles an interrupt before the first prompt is sent without a stray cancellation" do
    WorkshopFixture.open do |editor, root|
      session = A::Session.new(editor, SessionFixture.profile, :plan)
      session.submit("hold")
      session.interrupt
      session.interrupt
      SessionFixture.pump(session) { !session.busy? }
      session.can_continue?.should be_true
      session.submit("new direction")
      SessionFixture.pump(session) { !session.busy? }
      session.reply.should contain("Reply plan/1")
      File.exists?(File.join(root, "cancelled")).should be_false
    ensure
      session.try &.close
    end
  end

  it "closes a nonresponsive adapter instead of overlapping the next turn" do
    WorkshopFixture.open do |editor, root|
      session = A::Session.new(editor, SessionFixture.profile, :plan, interrupt_timeout: 250.milliseconds)
      session.submit("ignore cancel")
      SessionFixture.pump(session) { !session.reply.empty? }
      session.interrupt
      session.interrupting?.should be_true
      session.busy?.should be_true
      SessionFixture.pump(session) { !session.busy? }
      session.closed?.should be_true
      session.can_continue?.should be_false
      session.error.to_s.should contain("did not stop")
      File.exists?(File.join(root, "cancelled")).should be_true
    ensure
      session.try &.close
    end
  end

  it "cancels the adapter's outstanding approval and notifies the session without blocking the UI" do
    WorkshopFixture.open do |editor, root|
      session = A::Session.new(editor, SessionFixture.profile, A::Mode::Build)
      session.submit("cancel")
      SessionFixture.pump(session) { !session.permissions.pending.nil? || !session.busy? }
      session.permissions.pending.should_not be_nil
      session.cancel
      SessionFixture.pump(session) { File.exists?(File.join(root, "cancelled")) && File.exists?(File.join(root, "outcome")) }
      File.read(File.join(root, "outcome")).should eq("cancelled")
      session.busy?.should be_false
      session.permissions.pending.should be_nil
    ensure
      session.try &.close
    end
  end

  it "does not send Plan prompts to an adapter without a read-only mode" do
    WorkshopFixture.open do |editor, _|
      session = A::Session.new(editor, SessionFixture.profile("unsafe"), A::Mode::Plan)
      session.submit("must not run")
      SessionFixture.pump(session) { !session.busy? }
      session.reply.should be_empty
      session.error.to_s.should contain("Plan")
    ensure
      session.try &.close
    end
  end
end
