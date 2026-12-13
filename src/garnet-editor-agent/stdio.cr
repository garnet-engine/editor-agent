require "acp"
require "http/client"

module Garnet::Editor::Agent
  # ACP agents that don't advertise HTTP can launch the editor binary in
  # relay mode. It only forwards JSON-RPC lines to the same local, filtered
  # server. No Workshop window, project code or general editor token.
  module Stdio
    FLAG = "--garnet-agent-mcp"

    def self.config(url : String, token : String) : ACP::MCPServerConfig
      exe = Process.executable_path || raise ArgumentError.new("No executable for the Workshop MCP relay")
      port = URI.parse(url).port || raise ArgumentError.new("Missing Workshop port")
      ACP::MCPServerConfig.new("garnet", exe, [FLAG], {
        "GARNET_AGENT_PORT"  => port.to_s,
        "GARNET_AGENT_TOKEN" => token,
      })
    end

    def self.run : Nil
      port = ENV["GARNET_AGENT_PORT"].to_i
      token = ENV["GARNET_AGENT_TOKEN"]
      raise ArgumentError.new("Invalid MCP relay") unless port.in?(1..65535) && token.matches?(/\A[0-9a-f]{48}\z/)
      headers = HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{token}"}
      io = JSON::RPC::Transports::Line.stdio
      client = HTTP::Client.new("127.0.0.1", port)
      while message = io.read_message
        response = client.post("/mcp", headers: headers, body: message)
        next if response.status_code == 202
        break unless response.status_code == 200
        io.write_message(response.body)
      end
    ensure
      client.try &.close
    end
  end
end

if ARGV == [Garnet::Editor::Agent::Stdio::FLAG]
  begin
    Garnet::Editor::Agent::Stdio.run
    Process.exit(0)
  rescue
    Process.exit(1)
  end
end
