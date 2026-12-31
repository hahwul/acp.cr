require "./spec_helper"

describe ACP::Protocol::RawJson do
  it "ignores nested keys and uses the last field in each element" do
    raw = ACP::Protocol::RawJson
    record = %({"id":null,"id":"찾기","big":12345678901234567890123456,"extra":null})
    array = raw.from_json(%([null,{"id":"찾기","id":false},[{"id":"찾기"}],#{record},1]))
    array.unique_element_by?("id", "찾기").try(&.json).should eq(record)
    array.unique_element_by?("id", "missing").should be_nil
    raw.from_json(%([#{record},#{record}])).unique_element_by?("id", "찾기").should be_nil
    raw.from_json(%([#{record}])).unique_element_by?("id", "찾기").try(&.json).should eq(record)
  end
end
