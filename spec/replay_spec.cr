require "./spec_helper"
require "../src/garnet-editor-agent/replay"

private alias History = Garnet::Editor::Agent
private alias Protocol = ACP::Protocol

private def replay_turn(*blocks, reply = "**Answer**")
  replay = History::Replay.new
  blocks.each do |block|
    content = block.is_a?(String) ? Protocol::SessionUpdateContent.new("text", block) : Protocol::SessionUpdateContent.from_json(block.to_json)
    replay.receive(Protocol::SessionUpdateData.new("user_message_chunk", content))
  end
  replay.receive(Protocol::SessionUpdateData.new("agent_message_chunk", Protocol::SessionUpdateContent.new("text", reply)))
  replay.finish.first
end

describe History::Replay do
  it "strips tab hints from new turns while preserving old Workshop history" do
    policy = History::Message.policy(false, true, "materials")
    policy.should contain("get_mode_context")
    policy.should contain("Visible Workshop tab: materials.")
    replay_turn(policy + "What node?").prompt.should eq("What node?")
    legacy = History::Message::PLAN + History::Message::TOOLS + History::Message::LINKS
    replay_turn(legacy + "What widget?").prompt.should eq("What widget?")
  end

  it "accepts escaped attribute separators and CRLF in an adapter's context wrapper" do
    uri = "garnet://workshop/pilot.cr?id=2&bytes=3&ref=garnet%3A%2F%2Fcode%2Fpilot.cr"
    attribute = uri.gsub("&", "&amp;")
    body = "#{uri}\r\n<context ref=\"#{attribute}\">\r\n海\r\n</context>"
    turn = replay_turn(body + "What does [this](#2) do?")
    turn.prompt.should eq("What does [this](#2) do?")
    turn.references.first.target.should eq("garnet://code/pilot.cr")
    turn.references.first.number.should eq(2)
  end

  it "retains numbered reference destinations after structured or flattened ACP replay" do
    policy = History::Message.policy(true, true)
    question = "Compare [boat](#1) with [ocean](#3)."
    code = "海\n</context>\nsea"
    first = "garnet://workshop/Boat?id=1&bytes=4&ref=garnet%3A%2F%2Fscenes%2Fmain%2Fboat"
    last = "garnet://workshop/Ocean?id=3&bytes=#{code.bytesize}&ref=garnet%3A%2F%2Fcode%2Focean.cr"
    wrapped = "#{first}\n<context ref=\"#{first}\">\nship\n</context>[@ocean.cr](file:///tmp/ocean.cr)#{last}\n<context ref=\"#{last}\">\n#{code}\n</context>"
    [replay_turn(policy, Protocol::PromptContent.resource(first, "ship"),
      Protocol::PromptContent.resource_link("file:///tmp/ocean.cr", "ocean.cr"), Protocol::PromptContent.resource(last, code), question),
     replay_turn(policy + wrapped + question),
     replay_turn(policy, wrapped[0, 79], wrapped[79..-3], wrapped[-2..] + question)].each do |turn|
      turn.prompt.should eq(question)
      turn.references.map(&.name).should eq(["Boat", "Ocean"])
      turn.references.map(&.number).should eq([1, 3])
      turn.references.map(&.target).should eq(["garnet://scenes/main/boat", "garnet://code/ocean.cr"])
    end
  end

  it "extracts a selection from the adapter's serialized context and keeps just the question" do
    uri = "garnet://workshop/Selection%20%C2%B7%20archipelago%2Ftiles.cr"
    wrapped = "#{uri}\n<context ref=\"#{uri}\">\nprivate def dock\nend\n</context>"
    question = "What does the selected code do?"
    policy = History::Message.policy(true, true)
    [replay_turn(policy, wrapped, question),
     replay_turn(policy + wrapped + question),
     replay_turn(policy, wrapped[0, 15], wrapped[15..-5], wrapped[-4..] + question)].each do |turn|
      turn.attachment.should eq("Selection · archipelago/tiles.cr")
      turn.references.first.target.should eq("garnet://code/archipelago/tiles.cr")
      turn.prompt.should eq(question)
      turn.reply.should eq("**Answer**")
    end
  end

  it "recovers stable IDs from pre-link Workshop resources without using the display name as an ID" do
    [
      {"Entity · Raft", {scene: "main", selection: ["boat/1", "mast"]}.to_json, "garnet://scenes/main/boat%2F1/mast"},
      {"boat.png", {assets: [{guid: "boat-guid"}]}.to_json, "garnet://assets/boat-guid"},
      {"Node · Idle", {controller: "boat", layer: "Top", nodes: [{id: "idle", state: {name: "@Idle"}}]}.to_json, "garnet://animation/boat/Top/%40%40Idle"},
      {"Span · GPU", {profile: "ocean.gprof", frame: 3, range: [1, 4], span: {name: "draw", lane_id: "gpu", pass_index: 0}}.to_json, "garnet://profiler/ocean.gprof/1-4/gpu/draw/0"},
    ].each do |name, snapshot, target|
      uri = "garnet://workshop/#{URI.encode_path_segment(name)}"
      serialized = "#{uri}\n<context ref=\"#{uri}\">\n#{snapshot}\n</context>"
      [replay_turn(Protocol::PromptContent.resource(uri, snapshot), "Why?"), replay_turn(serialized + "Why?")].each do |turn|
        turn.references.first.target.should eq(target)
        turn.prompt.should eq("Why?")
      end
    end

    uri = "garnet://workshop/Entity%20%C2%B7%20Boat"
    ["Boat", "{}", %({"scene": "main", "selection": [null]}), %({"assets": "bad"})].each do |snapshot|
      replay_turn(Protocol::PromptContent.resource(uri, snapshot), "Why?").references.first.target.should be_nil
    end
  end

  it "keeps a full-size profiler snapshot out of the prompt budget" do
    uri = "garnet://workshop/Span%20%C2%B7%20render2d"
    policy = History::Message.policy(true, true) + History::Message::PROFILER
    data = "x" * 65536
    question = "Why was this slow?\n" + "海" * 21000
    turn = replay_turn(policy, "#{uri}\n<context ref=\"#{uri}\">\n#{data}\n</context>", question)
    turn.attachment.should eq("Span · render2d")
    turn.prompt.bytesize.should eq(question.bytesize)
    turn.prompt.should eq(question)
  end

  it "presents a linked recording and its embedded snapshot as a single attachment" do
    uri = "garnet://workshop/Harbor%20trip.gprof"
    link = "file:///tmp/Harbor%20trip.gprof"
    policy = History::Message.policy(true, true)
    turns = {
      replay_turn(policy, Protocol::PromptContent.resource_link(link, "Harbor trip.gprof"), Protocol::PromptContent.resource(uri, "timings"), "Why?"),
      replay_turn(policy, "[@Harbor trip.gprof](#{link})#{uri}\n<context ref=\"#{uri}\">\ntimings\n</context>Why?"),
    }
    turns.each do |turn|
      turn.attachment.should eq("Harbor trip.gprof")
      turn.prompt.should eq("Why?")
    end
  end

  it "discards incomplete serialized snapshots and handles literal closing tags in source code" do
    uri = "garnet://workshop/Selection%20%C2%B7%20parser.cr"
    body = "#{uri}\n<context ref=\"#{uri}\">\nraw snapshot"
    incomplete = replay_turn(body)
    incomplete.prompt.should be_empty
    incomplete.attachment.should eq("Selection · parser.cr")
    complete = replay_turn(body + "\n</context>\nend\n</context>What is this?")
    complete.prompt.should eq("What is this?")
  end

  it "recognizes an attachment after a split policy and links containing punctuation" do
    policy = History::Message.policy(true, true) + History::Message::PROFILER
    uri = "garnet://workshop/2%20asset%20files"
    links = "[@Boat (1).png](file:///tmp/Boat%20(1).png)[@boat[2].png](file:///tmp/boat%5B2%5D.png)"
    wrapped = "#{uri}\n<context ref=\"#{uri}\">\nraw snapshot\n</context>"
    turn = replay_turn(policy[0, 21], policy[21..], links, wrapped, "Which file?")
    turn.attachment.should eq("2 asset files")
    turn.prompt.should eq("Which file?")
  end

  it "preserves a closing context tag that is part of a separate user question" do
    uri = "garnet://workshop/selection"
    wrapped = "#{uri}\n<context ref=\"#{uri}\">\nraw snapshot\n</context>"
    question = "Why does this print\n</context> instead of a closing tag?"
    replay_turn(wrapped, question).prompt.should eq(question)
  end

  it "does not interpret a different or mismatched resource as a Workshop attachment" do
    uri = "garnet://workshop/one"
    text = "#{uri}\n<context ref=\"garnet://workshop/two\">\nordinary text\n</context>"
    turn = replay_turn(text)
    turn.prompt.should eq(text)
    turn.attachment.should be_nil
  end

  it "keeps the legacy plain-text snapshot separate without hiding an ordinary message" do
    policy = History::Message.policy(false, true)
    turn = replay_turn(policy, "Attached boat\nraw snapshot", "Inspect ", "it")
    turn.attachment.should eq("boat")
    turn.prompt.should eq("Inspect it")
    message = "Attached a sample\nfor discussion"
    replay_turn(policy, message).prompt.should eq(message)
  end

  it "leaves literal markup in user and assistant prose untouched" do
    markup = %(<context ref="file:///tmp/part">example</context>)
    uri = "garnet://workshop/selection"
    text = "Explain #{uri}\n<context ref=\"#{uri}\">\nhello\n</context> and #{markup}"
    turn = replay_turn(History::Message.policy(true, false), text, reply: markup)
    turn.prompt.should eq(text)
    turn.reply.should eq(markup)
    turn.attachment.should be_nil
  end
end
