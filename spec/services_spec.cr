require "./spec_helper"
require "../src/garnet-editor-agent/services"

private alias A = Garnet::Editor::Agent
private alias P = ACP::Protocol

private def with_client(mode : A::Mode, &)
  project = File.tempname("garnet-agent")
  Dir.mkdir_p(project)
  File.write(File.join(project, "file.cr"), "draft")
  mailbox = A::Mailbox.new
  gate = A::Permissions.new(mode, File.join(project, ".grants"))
  services = A::Services.new(A::Files.new(project), gate, mailbox)
  client, server = JSON::RPC::Transports::Memory.pair
  session = ACP::ClientSession.new(client, fs_handler: services, terminal_manager: mode.plan? ? nil : services,
    permission_handler: ->(request : P::PermissionRequestParams) { services.permission(request) })
  peer = JSON::RPC::Connection.new(server).start
  services.begin_turn("s1")
  yield services, gate, peer, session, project
ensure
  services.try &.finish_turn
  mailbox.try &.close
  peer.try &.close
  session.try &.close
  FileUtils.rm_rf(project) if project
end

private def rpc(services, peer, method, params, *, choice : A::Decision? = nil, cancel = false)
  done = Channel(JSON::Any | Exception).new(1)
  spawn do
    done.send(JSON.parse(peer.call(method, params, timeout: 3.seconds).to_json))
  rescue ex
    done.send(ex)
  end
  deadline = Time.instant + 4.seconds
  loop do
    services.mailbox.poll
    if services.permissions.pending
      if cancel
        services.finish_turn
      elsif choice
        services.permissions.resolve(choice)
        choice = nil
      else
        fail "Unexpected permission request"
      end
    end
    select
    when value = done.receive
      raise value if value.is_a?(Exception)
      return value
    else
      fail "RPC timeout" if Time.instant > deadline
      Fiber.yield
    end
  end
end

private def request(id = "c", session = "s1", input : String? = nil)
  tool = P::ToolCallUpdate.new(id, title: "An operation", kind: "execute", raw_input: input.try { |value| JSON.parse(value) })
  P::PermissionRequestParams.new([P::PermissionOption.new("forever", "allow_always"), P::PermissionOption.new("no", "reject_once"),
                                  P::PermissionOption.new("one", "allow_once")], session, tool)
end

describe A::Services do
  it "does not pass through permanent or ambiguous approval options, even in YOLO" do
    with_client(A::Mode::Yolo) do |services, _, peer, _, _|
      allow = P::PermissionOption.new("yes", "allow_once")
      permanent = P::PermissionOption.new("yes", "allow_always")
      reject = P::PermissionOption.new("no", "reject_once")
      [[permanent, reject], [allow, permanent, reject]].each do |options|
        params = P::PermissionRequestParams.new(options, "s1", request.tool_call)
        rpc(services, peer, P::REQUEST_PERMISSION, params)["outcome"]["optionId"].should eq("no")
      end
    end
  end

  it "exposes only reads in Plan and denies adapter requests with misleading titles" do
    with_client(A::Mode::Plan) do |services, _, peer, session, project|
      session.client_capabilities.fs.try(&.write_text_file?).should be_false
      session.client_capabilities.terminal?.should be_nil
      file = File.join(project, "file.cr")
      rpc(services, peer, P::FS_READ_TEXT_FILE, P::FSReadTextFileParams.new("s1", file))["content"].should eq("draft")
      expect_raises(JSON::RPC::RemoteError) { rpc(services, peer, P::FS_WRITE_TEXT_FILE, P::FSWriteTextFileParams.new("s1", file, "new")) }
      expect_raises(JSON::RPC::RemoteError) { rpc(services, peer, P::TERMINAL_CREATE, P::TerminalCreateParams.new("s1", "bash")) }
      rpc(services, peer, P::REQUEST_PERMISSION, request)["outcome"]["optionId"].should eq("no")
    end
  end

  it "gates direct file calls even without an adapter permission request" do
    with_client(A::Mode::Build) do |services, _, peer, _, project|
      path = File.join(project, "file.cr")
      change = P::FSWriteTextFileParams.new("s1", path, "new")
      expect_raises(JSON::RPC::RemoteError) { rpc(services, peer, P::FS_WRITE_TEXT_FILE, change, choice: :deny) }
      File.read(path).should eq("draft")
      rpc(services, peer, P::FS_WRITE_TEXT_FILE, change, choice: :session)
      File.read(path).should eq("new")
      services.finish_turn
      services.begin_turn("s1")
      rpc(services, peer, P::FS_WRITE_TEXT_FILE, P::FSWriteTextFileParams.new("s1", path, "third"))
      File.read(path).should eq("third")
      expect_raises(JSON::RPC::RemoteError) { rpc(services, peer, P::FS_WRITE_TEXT_FILE, P::FSWriteTextFileParams.new("wrong", path, "bad")) }
      services.finish_turn
      expect_raises(JSON::RPC::RemoteError) { rpc(services, peer, P::FS_READ_TEXT_FILE, P::FSReadTextFileParams.new("s1", path)) }
    end
  end

  it "intercepts direct terminal requests and matches exact commands only" do
    with_client(A::Mode::Build) do |services, _, peer, _, project|
      command = P::TerminalCreateParams.new("s1", A::Command.bash_path, ["-c", "printf hello"], cwd: project)
      expect_raises(JSON::RPC::RemoteError) { rpc(services, peer, P::TERMINAL_CREATE, command, choice: :deny) }
      created = rpc(services, peer, P::TERMINAL_CREATE, command, choice: :always)
      id = created["terminalId"].as_s
      rpc(services, peer, P::TERMINAL_WAIT_FOR_EXIT, P::TerminalWaitForExitParams.new("s1", id))["exitCode"].should eq(0)
      rpc(services, peer, P::TERMINAL_OUTPUT, P::TerminalOutputParams.new("s1", id))["output"].should eq("hello")
      rpc(services, peer, P::TERMINAL_RELEASE, P::TerminalReleaseParams.new("s1", id))
      rpc(services, peer, P::TERMINAL_CREATE, command)
      changed = P::TerminalCreateParams.new("s1", A::Command.bash_path, ["-c", "printf different"])
      expect_raises(JSON::RPC::RemoteError) { rpc(services, peer, P::TERMINAL_CREATE, changed, choice: :deny) }
    end
  end

  it "merges partial tool updates by ID and keeps remembered grants on the client" do
    with_client(A::Mode::Build) do |services, _, peer, _, _|
      services.observe(P::SessionUpdateParams.from_json(%({"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"c","title":"Run","kind":"execute","rawInput":{"command":"echo hello"}}})))
      services.observe(P::SessionUpdateParams.from_json(%({"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"c","status":"pending"}})))
      rpc(services, peer, P::REQUEST_PERMISSION, request, choice: :session)["outcome"]["optionId"].should eq("one")
      rpc(services, peer, P::REQUEST_PERMISSION, request)["outcome"]["optionId"].should eq("one")
      other = request(input: %({"command":"echo something else"}))
      rpc(services, peer, P::REQUEST_PERMISSION, other, choice: :deny)["outcome"]["optionId"].should eq("no")
      rpc(services, peer, P::REQUEST_PERMISSION, request(session: "other"))["outcome"]["outcome"].should eq("cancelled")
      rpc(services, peer, P::REQUEST_PERMISSION, other, cancel: true)["outcome"]["outcome"].should eq("cancelled")
    end
  end

  it "allows YOLO requests for the current session with no lasting adapter permission" do
    with_client(A::Mode::Yolo) do |services, _, peer, _, project|
      rpc(services, peer, P::REQUEST_PERMISSION, request)["outcome"]["optionId"].should eq("one")
      path = File.join(project, "file.cr")
      rpc(services, peer, P::FS_WRITE_TEXT_FILE, P::FSWriteTextFileParams.new("s1", path, "yolo"))
      File.read(path).should eq("yolo")
      expect_raises(JSON::RPC::RemoteError) { rpc(services, peer, P::FS_WRITE_TEXT_FILE, P::FSWriteTextFileParams.new("s1", "../other", "no")) }
    end
  end
end
