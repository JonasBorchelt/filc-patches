# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Group 6 (interpreters/python): fannkuch-redux n=9


def fannkuch(n):
    p = list(range(n))
    q = list(range(n))
    s = list(range(n))
    sign = 1
    maxflips = 0
    checksum = 0
    while True:
        q1 = p[0]
        if q1 != 0:
            for i in range(1, n):
                q[i] = p[i]
            flips = 1
            while True:
                qq = q[q1]
                if qq == 0:
                    checksum += sign * flips
                    if flips > maxflips:
                        maxflips = flips
                    break
                q[q1] = q1
                if q1 >= 3:
                    i, j = 1, q1 - 1
                    while i < j:
                        q[i], q[j] = q[j], q[i]
                        i += 1
                        j -= 1
                q1 = qq
                flips += 1
        if sign == 1:
            p[0], p[1] = p[1], p[0]
            sign = -1
        else:
            p[1], p[2] = p[2], p[1]
            sign = 1
            for i in range(2, n):
                sx = s[i]
                if sx != 0:
                    s[i] = sx - 1
                    break
                if i == n - 1:
                    return checksum, maxflips
                s[i] = i
                t = p[0]
                for j in range(i + 1):
                    p[j] = p[j + 1]
                p[i + 1] = t


import sys

n = int(sys.argv[1]) if len(sys.argv) > 1 else 9
checksum, flips = fannkuch(n)
if n == 9:
    assert checksum == 8629 and flips == 30, f"mismatch: {checksum}, {flips}"
else:
    assert flips > 0, f"mismatch: {checksum}, {flips}"
print(f"RESULT python_fannkuch {checksum} {flips}")
