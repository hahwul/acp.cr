require "../src/acp/protocol/raw_json"
require "digest/crc32"

# Measure the operation only. Keep the result live and verify it outside the loop.
private def measure(&)
  # A fixed amount of work lets external tools compare CPU time and peak RSS.
  if ARGV.includes?("--fixed")
    before = GC.stats.total_bytes
    start = Time.instant
    value = yield
    99.times { value = yield }
    elapsed = (Time.instant - start).total_nanoseconds
    allocated = GC.stats.total_bytes - before
    return {Digest::CRC32.checksum(value.to_s), elapsed / 100, allocated / 100}
  end

  value = yield
  count = 1
  loop do
    start = Time.instant
    count.times { value = yield }
    break if Time.instant - start >= 1.millisecond || count >= 65536
    count *= 2
  end

  times = [] of Float64
  allocations = [] of Float64
  5.times do
    before = GC.stats.total_bytes
    start = Time.instant
    count.times { value = yield }
    times << (Time.instant - start).total_nanoseconds / count
    allocations << (GC.stats.total_bytes - before) / count
  end
  {Digest::CRC32.checksum(value.to_s), times.sort![2], allocations.sort![2]}
end

private def run_case(op, fixture, size)
  if op.in?({"delete-first", "delete-inner", "replace-wide", "add-wide", "add-object"})
    return run_batch_case(op, fixture, size)
  end

  if op.in?({"first", "middle", "last", "ambiguous", "missing"})
    return run_extended_case(op, fixture, size)
  end

  atom = case fixture
         when "plain"   then %({"text":"hello"})
         when "unicode" then %({"text":"안녕하세요"})
         when "wide"    then %({"n":18446744073709551616123})
         when "nulls"   then %({"a":null,"b":false})
         when "nested"  then %({"a":[{"type":"text","value":"abc"}]})
         else                raise "Unknown fixture"
         end
  array = "[" + Array.new(size, atom).join(",") + "]"
  source = %({"params":#{array},"id":1,"method":"run"})
  raw = ACP::Protocol::RawJson
  id = raw.from_json("2")
  case op
  when "array"   then measure { raw.from_json(array).json }
  when "request" then measure { raw.from_json(source).json }
  when "field"   then measure { raw.from_json(source).field("params").try(&.json) }
  when "replace" then measure { raw.from_json(source).with_field("id", id).json }
  when "omit"    then measure { raw.from_json(source).without_field("method").json }
  else                raise "Unknown operation"
  end
end

private def run_extended_case(op, fixture, size)
  entries = Array.new(size) do |i|
    id = case op
         when "first"     then i.zero?
         when "middle"    then i == size // 2
         when "last"      then i == size - 1
         when "ambiguous" then i.zero? || i == size - 1
         when "missing"   then false
         else                  raise "Unknown position"
         end
    key = id ? "target" : "row#{i}"
    case fixture
    when "short"    then %({"id":"#{key}"})
    when "detail"   then %({"meta":{"values":[1,2,null,true]},"id":"#{key}"})
    when "repeated" then %({"id":null,"id":"#{key}","flag":false})
    when "number"   then %({"id":"#{key}","n":18446744073709551616123})
    when "mixed"    then id || i.even? ? %({"id":"#{key}","name":"한글"}) : %([null,"target"])
    else                 raise "Unknown record"
    end
  end
  array = ACP::Protocol::RawJson.from_json("[#{entries.join(",")}]")
  measure { array.unique_element_by?("id", "target").try(&.json) }
end

private def run_batch_case(op, fixture, size)
  atom = case fixture
         when "scalar"    then "42"
         when "wide-int"  then "184467440737095516161234"
         when "items"     then %([{"n":null},"text",42])
         when "multibyte" then %("한글")
         when "metadata"  then %({"nested":{"key":true,"more":[1,2,3]}})
         else                  raise "Unknown value"
         end
  members = Array.new(size) { |i| %("key#{i}":#{atom}) }
  raw = ACP::Protocol::RawJson
  value = raw.from_json("{#{members.join(",")}}")
  number = raw.from_json("184467440737095516171")
  part = raw.from_json(%({"name":"sample","active":true}))
  middle = "key#{size//2}"
  case op
  when "delete-first" then measure { value.without_field("key0").json }
  when "delete-inner" then measure { value.without_field(middle).json }
  when "replace-wide" then measure { value.with_field(middle, number).json }
  when "add-wide"     then measure { value.with_field("new", number).json }
  when "add-object"   then measure { value.with_field("new", part).json }
  else                     raise "Unknown edit"
  end
end

# Read a subset or the entire case file on standard input.
STDIN.each_line do |line|
  next if line.empty? || line.starts_with?('#')
  fields = line.split('\t')
  crc, elapsed, allocated = run_case(fields[0], fields[1], fields[2].to_i)
  if expected = fields[3]?
    raise "Result changed for #{line} (got #{crc})" unless expected.to_u32 == crc
  end
  puts "#{fields[0]}\t#{fields[1]}\t#{fields[2]}\t#{crc}\t#{elapsed.round(2)}\t#{allocated.round(2)}"
  STDOUT.flush
end
