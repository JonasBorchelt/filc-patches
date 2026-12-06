<?php
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Group 6 (interpreters/php8.5): binary-trees depth 14

function make_tree(int $depth): array {
    if ($depth > 0) {
        $d = $depth - 1;
        return [make_tree($d), make_tree($d)];
    }
    return [null, null];
}

function check_tree(array $node): int {
    if ($node[0] === null) {
        return 1;
    }
    return 1 + check_tree($node[0]) + check_tree($node[1]);
}

$maxdepth = 14;
$long_lived = make_tree($maxdepth);
$total = 0;
for ($depth = 4; $depth <= $maxdepth; $depth += 2) {
    $iterations = 1 << ($maxdepth - $depth + 4);
    $check = 0;
    for ($i = 0; $i < $iterations; ++$i) {
        $check += check_tree(make_tree($depth));
    }
    $total += $check;
}
$total += check_tree($long_lived);
if ($total !== 3156655) {
    fwrite(STDERR, "mismatch: $total\n");
    exit(1);
}
echo "RESULT php_binarytrees $total\n";
