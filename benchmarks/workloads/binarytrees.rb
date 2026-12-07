# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Group 6 (interpreters/ruby4.0): binary-trees depth 14

def make_tree(depth)
  if depth > 0
    d = depth - 1
    [make_tree(d), make_tree(d)]
  else
    [nil, nil]
  end
end

def check_tree(node)
  l, r = node
  return 1 unless l
  1 + check_tree(l) + check_tree(r)
end

maxdepth = ARGV[0] ? Integer(ARGV[0], 10) : 14
long_lived = make_tree(maxdepth)
total = 0
depth = 4
while depth <= maxdepth
  iterations = 1 << (maxdepth - depth + 4)
  check = 0
  i = 0
  while i < iterations
    check += check_tree(make_tree(depth))
    i += 1
  end
  total += check
  depth += 2
end
total += check_tree(long_lived)
if maxdepth == 14
  raise "mismatch: #{total}" unless total == 3156655
else
  raise "mismatch: #{total}" unless total > 0
end
puts "RESULT ruby_binarytrees #{total}"
