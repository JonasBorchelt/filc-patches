# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Group 6 (interpreters/ruby4.0): JSON generate/parse loop

require "json"

obj = {
  "name" => "filc-bench",
  "items" => (0...64).map { |i| { "id" => i, "k" => "item_#{i}", "vals" => [i, i * 2, i * 3] } }
}
reps = ARGV[0] ? Integer(ARGV[0], 10) : 800
acc = 0
reps.times do
  s = JSON.generate(obj)
  parsed = JSON.parse(s)
  acc += parsed["items"].length
end
raise "mismatch: #{acc}" unless acc == reps * 64
puts "RESULT ruby_json_loop #{acc}"
