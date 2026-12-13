require "./spec_helper"
require "../src/garnet-editor-agent/shell"

private alias A = Garnet::Editor::Agent

private def temporary_project(&)
  root = File.tempname("agent-shell")
  Dir.mkdir_p(root)
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

describe A::Shell do
  it "prepares the exact command and directory for review without running it" do
    temporary_project do |root|
      shell = A::Shell.new
      cmd = A::Command.bash(root, "echo 123 > approval.txt")
      cmd.action.detail.should contain("echo 123 > approval.txt")
      cmd.action.detail.should contain(root)
      cmd.action.key.should_not eq(A::Command.bash(root, "echo 456 > approval.txt").action.key)
      cmd.action.key.should_not eq(A::Command.bash(Dir.tempdir, "echo 123 > approval.txt").action.key)
      File.exists?(File.join(root, "approval.txt")).should be_false
      terminal = shell.start(cmd)
      terminal.wait.exit_code.should eq(0)
      File.read(File.join(root, "approval.txt")).strip.should eq("123")
      shell.close
    end
  end

  it "captures final output and exit status with a bounded tail and clean environment" do
    temporary_project do |root|
      shell = A::Shell.new
      ENV["GARNET_TEST_SENSITIVE"] = "private"
      begin
        terminal = shell.start(A::Command.bash(root, "printf %s \"$GARNET_TEST_SENSITIVE\"; printf hi >&2; exit 7"))
        terminal.wait.exit_code.should eq(7)
        terminal.wait.exit_code.should eq(7)
        terminal.output.output.should eq("hi")
        short = shell.start(A::Command.bash(root, "printf 0123456789", limit: 5))
        short.wait.exit_code.should eq(0)
        short.output.output.should eq("56789")
        short.output.truncated?.should be_true
      ensure
        shell.close
        ENV.delete("GARNET_TEST_SENSITIVE")
      end
    end
  end

  it "stops a running command on close and refuses further calls" do
    shell = A::Shell.new
    terminal = shell.start(A::Command.bash(Dir.tempdir, "sleep 20"))
    shell.close
    done = Channel(Nil).new(1)
    spawn { terminal.wait; done.send(nil) }
    select
    when done.receive
    when timeout(3.seconds)
      fail "command leaked past shutdown"
    end
    expect_raises(ArgumentError) { shell.start(A::Command.bash(Dir.tempdir, "echo no")) }
  end

  it "terminates commands at their deadline" do
    shell = A::Shell.new(100.milliseconds)
    terminal = shell.start(A::Command.bash(Dir.tempdir, "sleep 10"))
    start = Time.instant
    terminal.wait
    (Time.instant - start).should be < 3.seconds
    terminal.timed_out?.should be_true
    shell.close
  end
end
