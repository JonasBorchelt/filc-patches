# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Group 6 (interpreters/ruby4.0): JSON generate/parse loop

require "json"

obj = {
  "name" => "filc-bench",
  "items" => (0...64).map { |i| { "id" => i, "k" => "item_#{i}", "vals" => [i, i * 2, i * 3] } }
}
acc = 0
800.times do
  s = JSON.generate(obj)
  parsed = JSON.parse(s)
  acc += parsed["items"].length
end
raise "mismatch: #{acc}" unless acc == 51200
puts "RESULT ruby_json_loop #{acc}"
