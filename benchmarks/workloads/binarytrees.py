# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Group 6 (interpreters/python): binary-trees depth 14


def make_tree(depth):
    if depth > 0:
        d = depth - 1
        return (make_tree(d), make_tree(d))
    return (None, None)


def check_tree(node):
    l, r = node
    if l is None:
        return 1
    return 1 + check_tree(l) + check_tree(r)


maxdepth = 14
long_lived = make_tree(maxdepth)
total = 0
for depth in range(4, maxdepth + 1, 2):
    iterations = 1 << (maxdepth - depth + 4)
    check = 0
    for _ in range(iterations):
        check += check_tree(make_tree(depth))
    total += check
total += check_tree(long_lived)
assert total == 3156655, f"mismatch: {total}"
print(f"RESULT python_binarytrees {total}")
