-- SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
-- Group 6 (interpreters/lua): binary-trees depth 14

local function bottom_up_tree(depth)
  if depth > 0 then
    depth = depth - 1
    return { bottom_up_tree(depth), bottom_up_tree(depth) }
  else
    return {}
  end
end

local function item_check(tree)
  if tree[1] then
    return 1 + item_check(tree[1]) + item_check(tree[2])
  else
    return 1
  end
end

local maxdepth = 14
local long_lived = bottom_up_tree(maxdepth)
local total = 0
for depth = 4, maxdepth, 2 do
  local iterations = 2 ^ (maxdepth - depth + 4)
  local check = 0
  for _ = 1, iterations do
    check = check + item_check(bottom_up_tree(depth))
  end
  total = total + check
end
total = total + item_check(long_lived)
assert(total == 3156655, "mismatch: " .. tostring(total))
print("RESULT lua_binarytrees " .. tostring(total))
