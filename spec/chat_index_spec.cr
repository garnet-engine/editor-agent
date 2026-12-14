require "./spec_helper"
require "../src/garnet-editor-agent/chat_index"

private alias Chats = Garnet::Editor::Agent

describe Chats::ChatIndex do
  it "bounds project history, distinguishes adapters and removes an entry without touching other chats" do
    original = ENV["XDG_CONFIG_HOME"]?
    temp = File.tempname("chat-index")
    root = File.join(temp, "game")
    Dir.mkdir_p(root)
    ENV["XDG_CONFIG_HOME"] = File.join(temp, "config")
    index = Chats::ChatIndex.new(root)
    52.times do |number|
      index.remember(Chats::SavedChat.new("adapter", number.to_s, "Chat #{number}"))
    end
    index.entries.size.should eq(50)
    index.entries.last.session.should eq("2")
    old = index.entries.last
    index.remember(old)
    index.entries.first.should eq(old)
    index.entries.count(old).should eq(1)
    other = Chats::SavedChat.new("another adapter", old.session, "Same ID")
    index.remember(other)
    index.forget(old)
    index.entries.should_not contain(old)
    index.entries.first.should eq(other)
    file = Dir.glob(File.join(temp, "config", "garnet", "agent", "conversations", "*.json")).first
    File.write(file, "[incomplete")
    index.entries.should be_empty
    index.remember(old)
    index.entries.should eq([old])
  ensure
    ENV["XDG_CONFIG_HOME"] = original
    FileUtils.rm_rf(temp) if temp
  end
end
