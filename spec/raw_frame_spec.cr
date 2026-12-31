require "./spec_helper"

describe ACP::Protocol::RawJson do
  it "checks one complete frame while retaining exact nested numbers" do
    source = %({ "params": [18446744073709551616123,1.20e+3,null], "id": 2 })
    ACP::Protocol::RawJson.from_json(source).json.should eq(%({"params":[18446744073709551616123,1.20e+3,null],"id":2}))
    ["1 true", "{} []", "[1] null", %({"id":}), %({"params":[1,]})].each do |bad|
      expect_raises(JSON::ParseException) { ACP::Protocol::RawJson.from_json(bad) }
    end
  end
end
