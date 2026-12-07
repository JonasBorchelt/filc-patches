<?php
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
// Group 6 (interpreters/php8.5): fannkuch-redux n=9

function fannkuch(int $n): array {
    $p = range(0, $n - 1);
    $q = range(0, $n - 1);
    $s = range(0, $n - 1);
    $sign = 1;
    $maxflips = 0;
    $checksum = 0;
    while (true) {
        $q1 = $p[0];
        if ($q1 !== 0) {
            for ($i = 1; $i < $n; ++$i) {
                $q[$i] = $p[$i];
            }
            $flips = 1;
            while (true) {
                $qq = $q[$q1];
                if ($qq === 0) {
                    $checksum += $sign * $flips;
                    if ($flips > $maxflips) {
                        $maxflips = $flips;
                    }
                    break;
                }
                $q[$q1] = $q1;
                if ($q1 >= 3) {
                    $i = 1;
                    $j = $q1 - 1;
                    while ($i < $j) {
                        $tmp = $q[$i];
                        $q[$i] = $q[$j];
                        $q[$j] = $tmp;
                        ++$i;
                        --$j;
                    }
                }
                $q1 = $qq;
                ++$flips;
            }
        }
        if ($sign === 1) {
            $tmp = $p[0];
            $p[0] = $p[1];
            $p[1] = $tmp;
            $sign = -1;
        } else {
            $tmp = $p[1];
            $p[1] = $p[2];
            $p[2] = $tmp;
            $sign = 1;
            for ($i = 2; $i < $n; ++$i) {
                $sx = $s[$i];
                if ($sx !== 0) {
                    $s[$i] = $sx - 1;
                    break;
                }
                if ($i === $n - 1) {
                    return [$checksum, $maxflips];
                }
                $s[$i] = $i;
                $t = $p[0];
                for ($j = 0; $j <= $i; ++$j) {
                    $p[$j] = $p[$j + 1];
                }
                $p[$i + 1] = $t;
            }
        }
    }
}

$n = isset($argv[1]) ? (int)$argv[1] : 9;
[$checksum, $flips] = fannkuch($n);
if (($n === 9 && ($checksum !== 8629 || $flips !== 30)) || ($n !== 9 && $flips <= 0)) {
    fwrite(STDERR, "mismatch: $checksum $flips\n");
    exit(1);
}
echo "RESULT php_fannkuch $checksum $flips\n";
