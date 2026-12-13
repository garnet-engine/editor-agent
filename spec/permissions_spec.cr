require "./spec_helper"
require "../src/garnet-editor-agent/permissions"

private alias A = Garnet::Editor::Agent

private def grant_dir(&)
  root = File.tempname("garnet-permissions")
  Dir.mkdir_p(root)
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

describe A::ProjectPaths do
  it "distinguishes a project from siblings using Windows and POSIX path components" do
    project = Path.windows("C:\\port\\game")
    file = Path.windows("C:/port/game\\src/pilot.cr")
    A::ProjectPaths.relative?(file, project).try(&.to_posix.to_s).should eq("src/pilot.cr")
    A::ProjectPaths.relative?(project, project).try(&.to_s).should eq(".")
    A::ProjectPaths.relative?(Path.windows("C:\\port\\game-2\\pilot.cr"), project).should be_nil
    A::ProjectPaths.relative?(Path.windows("D:\\port\\game\\pilot.cr"), project).should be_nil
    A::ProjectPaths.relative?(Path.posix("/port/game/pilot.cr"), Path.posix("/port/game")).try(&.to_s).should eq("pilot.cr")
    A::ProjectPaths.relative?(Path.posix("/port/Game/pilot.cr"), Path.posix("/port/game")).should be_nil
  end
end

describe A::Permissions do
  it "keeps durable approval markers outside the project and separate per adapter" do
    grant_dir do |dir|
      original = ENV["XDG_CONFIG_HOME"]?
      begin
        ENV["XDG_CONFIG_HOME"] = File.join(dir, "config")
        project = File.join(dir, "project")
        Dir.mkdir(project)
        first = A::Permissions.directory(project, "one")
        first.should_not eq(A::Permissions.directory(project, "two"))
        ENV["XDG_CONFIG_HOME"] = "config"
        fallback = A::Permissions.directory(project, "one") || fail("no user config directory")
        Path[fallback].absolute?.should be_true
        nested = File.join(project, "nested")
        Dir.mkdir(nested)
        ENV["XDG_CONFIG_HOME"] = nested
        outside = A::Permissions.directory(project, "one") || fail("no user config directory")
        outside.should eq(fallback)
      ensure
        ENV["XDG_CONFIG_HOME"] = original
      end
    end
  end

  it "denies writes in Plan even when previously trusted and allows YOLO without remembering" do
    grant_dir do |dir|
      rule = A::Action.new("Bash", "echo test", "echo test")
      answers = [] of A::Decision
      build = A::Permissions.new(:build, dir)
      build.request(rule) { |answer| answers << answer }
      answers.should be_empty
      build.resolve(:always)
      plan = A::Permissions.new(:plan, dir)
      plan.request(rule) { |answer| answers << answer }
      plan.pending.should be_nil
      yolo = A::Permissions.new(:yolo, dir)
      other = A::Action.new("Bash", "echo new", "echo new")
      yolo.request(other) { |answer| answers << answer }
      yolo.pending.should be_nil
      answers.should eq([A::Decision::Always, A::Decision::Deny, A::Decision::Once])
      build.request(other) { |answer| answers << answer }
      build.pending.should eq(other)
    end
  end

  it "applies once, session and durable grants only at their selected scope and supports revocation" do
    grant_dir do |dir|
      action = A::Action.new("Write", "first", "/tmp/one")
      second_edit = A::Action.new("Write", "next", "/tmp/one")
      other = A::Action.new("Write", "other", "/tmp/two")
      answers = [] of A::Decision
      gate = A::Permissions.new(:build, dir)
      gate.request(action) { |answer| answers << answer }
      gate.request(second_edit) { |answer| answers << answer }
      gate.resolve(:once)
      gate.pending.should eq(second_edit)
      gate.resolve(:session)
      gate.request(action) { |answer| answers << answer }
      answers.size.should eq(3)
      gate.pending.should be_nil
      gate.request(other) { |answer| answers << answer }
      gate.pending.should eq(other)
      gate.resolve(:always)
      another = A::Permissions.new(:build, dir)
      another.request(other) { |answer| answers << answer }
      another.pending.should be_nil
      another.request(action) { |answer| answers << answer }
      another.pending.should eq(action)
      another.resolve(:deny)
      another.forget
      A::Permissions.new(:build, dir).request(other) { fail "stale approval" }
      answers.last.deny?.should be_true
    end
  end

  it "resolves queued requests in order, cancels outstanding approvals, and rejects stale answers" do
    grant_dir do |dir|
      gate = A::Permissions.new(:build, dir)
      req = A::Action.new("Bash", "printf hello", "printf hello")
      answers = [] of A::Decision
      3.times { gate.request(req) { |decision| answers << decision } }
      token = gate.request_id
      gate.resolve(:deny, token)
      gate.resolve(:always, token)
      answers.size.should eq(1)
      gate.cancel
      answers.should eq([A::Decision::Deny, A::Decision::Cancelled, A::Decision::Cancelled])
      gate.pending.should be_nil
      gate.request(req) { fail "unexpected grant" }
    end
  end

  it "never treats an opaque title as a reusable grant" do
    grant_dir do |dir|
      gate = A::Permissions.new(:build, dir)
      opaque = A::Action.new("Adapter", "Run", nil)
      gate.request(opaque, &.once?.should(be_true))
      gate.resolve(:always)
      gate.request(opaque) { fail "unscoped approval" }
      gate.pending.should eq(opaque)
    end
  end
end
