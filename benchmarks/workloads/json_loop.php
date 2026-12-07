<?php
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Group 6 (interpreters/php8.5): JSON encode/decode loop

$items = [];
for ($i = 0; $i < 64; ++$i) {
    $items[] = ["id" => $i, "k" => "item_$i", "vals" => [$i, $i * 2, $i * 3]];
}
$obj = ["name" => "filc-bench", "items" => $items];
$reps = isset($argv[1]) ? (int)$argv[1] : 1200;
$acc = 0;
for ($r = 0; $r < $reps; ++$r) {
    $s = json_encode($obj, JSON_THROW_ON_ERROR);
    $parsed = json_decode($s, true, 512, JSON_THROW_ON_ERROR);
    $acc += count($parsed["items"]);
}
if ($acc !== $reps * 64) {
    fwrite(STDERR, "mismatch: $acc\n");
    exit(1);
}
echo "RESULT php_json_loop $acc\n";
