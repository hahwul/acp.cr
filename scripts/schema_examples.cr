require "../src/acp"

alias V1 = ACP::Protocol
alias V2 = ACP::Protocol::V2

Dir.cd(ARGV.first) do
  File.write("v1-InitializeRequest.json", V1::InitializeParams.new(1_u16, V1::ClientCapabilities.new).to_json)
  File.write("v1-NewSessionRequest.json", V1::SessionNewParams.new("/workspace").to_json)
  File.write("v1-PromptRequest.json", V1::SessionPromptParams.new("s1", ACP::PromptBuilder.new.text("검증").build).to_json)
  File.write("v2-InitializeRequest.json", V2::InitializeParams.new(V2::Implementation.new("test", "1.0")).to_json)
  File.write("v2-NewSessionRequest.json", V2::SessionNewParams.new("/workspace").to_json)
  File.write("v2-PromptRequest.json", V2::SessionPromptParams.new("s1", [JSON.parse(%({"type":"text","text":"검증"}))]).to_json)

  # Validate the payloads directly, without the JSON-RPC envelope.
  %w[v1 v2].each do |version|
    schema = JSON.parse(File.read("#{version}.json"))
    %w[InitializeRequest NewSessionRequest PromptRequest].each do |name|
      wrapper = {
        "$schema" => schema["$schema"],
        "$defs"   => schema["$defs"],
        "$ref"    => "#/$defs/#{name}",
      }
      File.write("#{version}-#{name}.schema.json", wrapper.to_json)
    end
  end
end
