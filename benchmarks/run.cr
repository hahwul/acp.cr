require "../src/acp/protocol/raw_json"
require "digest/crc32"

# Measure the operation only. Keep the result live and verify it outside the loop.
private def measure(&)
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
