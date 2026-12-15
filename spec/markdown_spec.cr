require "./spec_helper"
require "./fixtures/workshop"
require "../src/garnet-editor-agent"

private alias ReplyUI = Garnet::UI
private alias ReplyView = Garnet::Editor::Agent::Markdown

private def with_reply(&)
  WorkshopFixture.open do |workspace, _|
    view = ReplyView.new(workspace)
    surface = ReplyUI::Root.new(view.entity, workspace.view.theme)
    begin
      yield view, surface, workspace
    ensure
      surface.close
    end
  end
end

describe ReplyView do
  it "opens explicit project references in a model reply without executing external URLs" do
    WorkshopFixture.open(project: true) do |workspace, root|
      view = ReplyView.new(workspace)
      surface = ReplyUI::Root.new(view.entity, workspace.view.theme)
      view.update("[Boat](garnet://scenes/main/boat) and [motion](garnet://animation/controller/base/idle)")
      frame = surface.layout(320_f32, 350_f32)
      link = frame.find(label: "Boat and motion").first[ReplyUI::RichCaption].on_link || fail("Missing message link")
      workspace.set_mode("code")
      ["garnet://scenes/main/gone", "garnet://scenes/missing/boat", "garnet://animation/controller/base/missing",
       "garnet://assets/gone", "garnet://code/../pilot.cr", "garnet://code/%2e%2e/pilot.cr", "garnet://code/pilot.cr#L99",
       "garnet://code/.garnet/mcp.json", "garnet://code/pilot.cr%00", "garnet://commands/workspace.save"].each do |target|
        link.call(target)
        workspace.mode.should eq("code")
        workspace.code_pane.tabs.should be_empty
        workspace.selection.should be_nil
      end
      link.call("garnet://scenes/main/boat")
      workspace.mode.should eq("scenes")
      workspace.selection.should eq("boat")
      link.call("garnet://assets/rock")
      workspace.mode.should eq("assets")
      workspace.plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode).selected.should eq([(workspace.mode_context.assets || fail("Missing assets")).entry("rock").guid])
      link.call("garnet://animation/controller/base/idle")
      workspace.mode.should eq("animation")
      workspace.frame(1440_f32, 900_f32)
      mode = workspace.plugins.mode("animation").mode.as(Garnet::Editor::AnimationMode)
      node = mode.attachment_sources.find!(&.kind.selection?).capture
      JSON.parse(node.text)["nodes"][0]["state"]["name"].should eq("idle")
      File.write(File.join(root, "boat trips.cr"), "sail\nsea\nship\n")
      link.call("garnet://code/boat%20trips.cr#L2-L3")
      workspace.mode.should eq("code")
      workspace.code_pane.active_buffer.try(&.selected_text).should eq("sea\nship")
    ensure
      surface.try &.close
    end
  end

  it "keeps source links usable in sorted table cells" do
    with_reply do |view, surface, workspace|
      view.update("Path | Location\n---|---\n[B](missing.cr) | first\n[A](pilot.cr) | second")
      router = ReplyUI::Router.new
      frame = surface.layout(320_f32, 300_f32)
      router.present(frame)
      router.activate(frame.find(role: :column_header, label: "Path").first)
      frame = surface.layout(320_f32, 300_f32)
      router.present(frame)
      box = frame.accessibility.find! { |item| item.role.cell? && item.label == "A" }.bounds
      router.move(box.x + 6_f32, box.y + 9_f32)
      router.down
      router.up
      workspace.mode.should eq("code")
      (workspace.code_pane.active_path || fail("No source file")).should end_with("pilot.cr")
    ensure
      router.try &.close
    end
  end

  it "opens a project source link at its line only on a click and keeps untrusted paths inert" do
    with_reply do |view, surface, workspace|
      root = workspace.mode_context.project_root || fail("Missing project directory")
      File.write(File.join(root, "pilot.cr"), "# captain\nsail\n")
      File.write(File.join(root, ".secret.cr"), "hidden\n")
      router = ReplyUI::Router.new
      click = ->(target : String) {
        view.update("[Pilot](#{target})")
        frame = surface.layout(320_f32, 400_f32)
        router.present(frame)
        node = frame.accessibility.find! { |entry| entry.label == "Pilot" }
        router.move(node.bounds.x + 3_f32, node.bounds.y + 5_f32)
        router.down
        router.up
      }
      {"https://example.org/pilot.cr", "../pilot.cr", ".secret.cr", "pilot.cr#L0", "missing.cr"}.each do |target|
        click.call(target)
        workspace.code_pane.tabs.should be_empty
      end
      view.update("[Pilot](pilot.cr#L2)")
      surface.layout(320_f32, 400_f32)
      workspace.code_pane.tabs.should be_empty
      click.call("pilot.cr#L2")
      workspace.mode.should eq("code")
      buffer = workspace.code_pane.active_buffer || fail("Project source did not open")
      buffer.path.should eq(File.join(root, "pilot.cr"))
      buffer.cursor.should eq(buffer.line_start(1))
      click.call("pilot.cr:1")
      buffer.cursor.should eq(0)
      click.call("pilot.cr:1-L2")
      buffer.selected_text.should eq("# captain\nsail")
      workspace.code_pane.tabs.size.should eq(1)
    ensure
      router.try &.close
    end
  end

  it "limits engine citations to the source directories of local Garnet shards" do
    old = ENV["GARNET_HOME"]?
    root = File.tempname("garnet-reply-engine")
    Dir.mkdir_p(File.join(root, "cli"))
    File.write(File.join(root, "cli", "shard.yml"), "name: garnet-cli\n")
    dir = File.join(root, "graphics")
    Dir.mkdir_p(File.join(dir, "src"))
    file = File.join(dir, "src", "water.cr")
    File.write(file, "# drawing\npass\n")
    File.write(File.join(dir, "private.cr"), "private\n")
    manifest = File.join(dir, "shard.yml")
    File.write(manifest, "name: unrelated\n")
    ENV["GARNET_HOME"] = root
    with_reply do |view, surface, workspace|
      target = "graphics/src/water.cr#L2-L3"
      view.update("[Water](#{target})")
      frame = surface.layout(360_f32, 400_f32)
      click = frame.find(label: "Water").first[ReplyUI::RichCaption].on_link || fail("No source link")
      click.call(target)
      workspace.code_pane.tabs.should be_empty
      File.write(manifest, "name: garnet-graphics\n")
      click.call("graphics/private.cr")
      click.call("graphics/src/../private.cr")
      workspace.code_pane.tabs.should be_empty
      click.call(target)
      buffer = workspace.code_pane.active_buffer || fail("Engine source did not open")
      buffer.path.should eq(File.realpath(file))
      buffer.cursor.should eq(buffer.line_start(1))
    end
  ensure
    ENV["GARNET_HOME"] = old
    FileUtils.rm_rf(root) if root
  end

  it "keeps long identifiers readable in prose, table cells and code at a narrow width" do
    with_reply do |view, surface, _|
      name = "a_very_long_symbol_name_with_no_spaces_at_all"
      view.update("See `#{name}`.\n\nName | Time\n---|---:\n#{name} | 4 ms\n\n```cr\n#{name} = 42\n```")
      frame = surface.layout(240_f32, 1400_f32)
      found = 0
      frame.accessibility.each do |node|
        next unless (label = node.entity[ReplyUI::RichCaption]?.try(&.label)) && label.plain_text.includes?(name)
        width = node.bounds.width - 2 * node.entity[ReplyUI::Style].layout.padding
        label.paragraph(width).width.should be <= width + 0.1
        found += 1
      end
      found.should eq(3)
    end
  end

  it "keeps completed blocks and their sort state while an unfinished fence streams" do
    with_reply do |view, surface, workspace|
      first = "# Findings\n\nPass | Time\n---- | ---:\nwater | 3 ms\nboat | 2 ms\n\n"
      view.update(first + "```cr\nclass Boat")
      frame = surface.layout(310_f32, 800_f32)
      heading = frame.find(label: "Findings").first
      table = frame.find(role: :table).first
      frame.find(label: "class Boat").first[ReplyUI::RichCaption].label.spans.first.style.color.should eq(workspace.code_pane.editor.theme.color_for("keyword"))
      router = ReplyUI::Router.new
      router.present(frame)
      router.activate(frame.find(role: :column_header, label: "Pass").first).should be_true
      view.update(first + "```cr\nclass Boat\nend\n```\n\n**Done**")
      frame = surface.layout(310_f32, 800_f32)
      frame.find(label: "Findings").first.should be(heading)
      frame.find(role: :table).first.should be(table)
      frame.find(role: :cell).first[ReplyUI::RichCaption].label.plain_text.should eq("boat")
      frame.find(label: "class Boat\nend").size.should eq(1)
      frame.find(label: "Done").size.should eq(1)
      workspace.code_pane.tabs.should be_empty
    ensure
      router.try &.close
    end
  end

  it "resolves nested inline markup and retains raw code, Unicode and escaped delimiters" do
    with_reply do |view, surface, _|
      view.update("## **Wind _speed_**\n\n*Sea* ~~lake~~ `a*b` \\*海\\* &amp; [pilot](pilot.cr#L1)  \nline two")
      frame = surface.layout(320_f32, 800_f32)
      title = frame.find(label: "Wind speed").first[ReplyUI::RichCaption].label
      title.size.should be > 14
      title.spans.last.style.italic?.should be_true
      title.spans.last.style.bold?.should be_true
      body = frame.find(label: "Sea lake a*b *海* & pilot\nline two").first[ReplyUI::RichCaption].label
      body.spans.find! { |span| span.text == "Sea" }.style.italic?.should be_true
      body.spans.find! { |span| span.text == "lake" }.style.strikethrough?.should be_true
      body.spans.find! { |span| span.text == "pilot" }.style.link.should eq("pilot.cr#L1")
      body.spans.find! { |span| span.text == "a*b" }.style.color.should_not be_nil
    end
  end

  it "promotes a streamed header to a table, preserving empty cells, alignment and literal pipes" do
    with_reply do |view, surface, _|
      view.update("| Part | Type | Time |")
      surface.layout(300_f32, 600_f32).find(role: :table).should be_empty
      view.update("| Part | Type | Time |\n|---|:----:|---:|\n| **Sea** \\| sky | `GPU` | 2 ms |\n|boat||3 ms|\n")
      frame = surface.layout(300_f32, 600_f32)
      frame.find(role: :column_header).size.should eq(3)
      cells = frame.find(role: :cell).map(&.[ReplyUI::RichCaption].label)
      cells.map(&.plain_text).should eq(["Sea | sky", "GPU", "2 ms", "boat", "", "3 ms"])
      cells[0].spans.first.style.bold?.should be_true
      cells[1].align.center?.should be_true
      cells[2].align.end?.should be_true
    end
  end

  it "renders lists, quotes, rules and literal unknown languages without interpreting HTML" do
    with_reply do |view, surface, _|
      view.update("> Deep\n> water\n\n1. First\n   - [x] **Second**\n\n---\n\n~~~unknown\r\n<unsafe> **sea**\r\n~~~")
      frame = surface.layout(300_f32, 900_f32)
      labels = frame.accessibility.map(&.label)
      labels.should contain("Deep water")
      labels.should contain("1.")
      labels.should contain("First")
      labels.should contain("Second")
      labels.should contain("<unsafe> **sea**")
      frame.find(role: :separator).size.should eq(1)
    end
  end

  it "bounds pathological output and discards old blocks on replacement" do
    with_reply do |view, surface, _|
      view.update(("# title\n\n" * 5000) + "last")
      frame = surface.layout(300_f32, 600_f32)
      frame.drawing.empty?.should be_false
      view.update("Replacement")
      frame = surface.layout(300_f32, 600_f32)
      frame.find(label: "title").should be_empty
      frame.find(label: "Replacement").size.should eq(1)
    end
  end
end
