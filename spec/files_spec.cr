require "./spec_helper"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-editor-agent/files"

private alias A = Garnet::Editor::Agent

private def with_files(&)
  root = File.tempname("garnet-project")
  Dir.mkdir_p(File.join(root, "src"))
  File.write(File.join(root, "src", "pilot.cr"), "old\nwind\n")
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  pane = Garnet::CodeEditor::CodePane.new(font)
  yield A::Files.new(root, pane), pane, root
ensure
  FileUtils.rm_rf(root) if root
end

describe A::Files do
  it "uses live text for reads, line ranges, search and edits and respects the existing undo history" do
    with_files do |files, pane, root|
      path = File.join(root, "src", "pilot.cr")
      draft = pane.open_file(path).as(Garnet::CodeEditor::CodeBuffer)
      draft.insert("draft\n")
      files.read("src/pilot.cr", 1, 2).should eq("draft\nold")
      files.read(path).should eq("draft\nold\nwind\n")
      files.search("draft").should contain("src/pilot.cr:1")
      files.list.should contain("src/pilot.cr")
      change = files.edit(path, "old", "new")
      change.action.detail.should contain("-old")
      change.action.detail.should contain("+new")
      files.apply(change).should contain("draft")
      draft.text.should eq("draft\nnew\nwind\n")
      File.read(path).should eq("old\nwind\n")
      draft.undo.should be_true
      draft.text.should eq("draft\nold\nwind\n")
      draft.dirty?.should be_true
    end
  end

  it "rejects edits made against a previous read or an invalidated approval" do
    with_files do |files, pane, root|
      path = File.join(root, "src", "pilot.cr")
      draft = pane.open_file(path).as(Garnet::CodeEditor::CodeBuffer)
      files.read(path)
      draft.insert("more")
      expect_raises(ArgumentError, /changed/) { files.write(path, "would overwrite") }
      files.read(path)
      change = files.write(path, "changed")
      draft.insert("again")
      expect_raises(ArgumentError, /changed/) { files.apply(change) }
      files.read(path)
      change = files.write(path, "changed")
      pane.close_tab(0)
      expect_raises(ArgumentError, /changed/) { files.apply(change) }
      files.read(path)
      change = files.write(path, "changed")
      File.write(path, "independent edit")
      expect_raises(ArgumentError, /changed/) { files.apply(change) }
      File.read(path).should eq("independent edit")
    end
  end

  it "creates files only on apply, rejects ambiguous edits and protects project state" do
    with_files do |files, _, root|
      file = File.join(root, "nested", "test.cr")
      change = files.write(file, "a\na\n")
      File.exists?(file).should be_false
      files.apply(change)
      files.read(file).should eq("a\na\n")
      expect_raises(ArgumentError) { files.edit(file, "a", "b") }
      expect_raises(ArgumentError) { files.edit(file, "z", "b") }
      File.write(File.join(root, "binary.bin"), "a\0b")
      [".garnet/mcp.json", ".GIT/config", ".env", "../outside", "binary.bin", "src/../bad", root + "-sibling/demo"].each do |bad|
        expect_raises(ArgumentError) { files.write(bad, "no") }
      end
      expect_raises(ArgumentError) { files.read(file, 0) }
      expect_raises(ArgumentError) { files.read(file, 1, -1) }
    end
  end

  {% unless flag?(:win32) %}
    it "does not follow links, including a parent replaced while reviewing" do
      with_files do |files, _, root|
        outside = File.tempname("outside")
        Dir.mkdir_p(outside)
        begin
          File.write(File.join(outside, "data"), "outside")
          change = files.write("link/new", "no")
          File.symlink(outside, File.join(root, "link"))
          expect_raises(ArgumentError) { files.read("link/data") }
          expect_raises(ArgumentError) { files.apply(change) }
          files.list.should_not contain("link/data")
          File.exists?(File.join(outside, "new")).should be_false
        ensure
          FileUtils.rm_rf(outside)
        end
      end
    end
  {% end %}
end
