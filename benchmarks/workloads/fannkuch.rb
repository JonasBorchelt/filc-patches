# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# Group 6 (interpreters/ruby4.0): fannkuch-redux n=9

def fannkuch(n)
  p = (0...n).to_a
  q = (0...n).to_a
  s = (0...n).to_a
  sign = 1
  maxflips = 0
  checksum = 0
  loop do
    q1 = p[0]
    if q1 != 0
      i = 1
      while i < n
        q[i] = p[i]
        i += 1
      end
      flips = 1
      loop do
        qq = q[q1]
        if qq == 0
          checksum += sign * flips
          maxflips = flips if flips > maxflips
          break
        end
        q[q1] = q1
        if q1 >= 3
          i = 1
          j = q1 - 1
          while i < j
            tmp = q[i]; q[i] = q[j]; q[j] = tmp
            i += 1; j -= 1
          end
        end
        q1 = qq
        flips += 1
      end
    end
    if sign == 1
      tmp = p[0]; p[0] = p[1]; p[1] = tmp
      sign = -1
    else
      tmp = p[1]; p[1] = p[2]; p[2] = tmp
      sign = 1
      i = 2
      while i < n
        sx = s[i]
        if sx != 0
          s[i] = sx - 1
          break
        end
        return [checksum, maxflips] if i == n - 1
        s[i] = i
        t = p[0]
        j = 0
        while j <= i
          p[j] = p[j + 1]
          j += 1
        end
        p[i + 1] = t
        i += 1
      end
    end
  end
end

n = ARGV[0] ? Integer(ARGV[0], 10) : 9
checksum, flips = fannkuch(n)
if n == 9
  raise "mismatch: #{checksum}, #{flips}" unless checksum == 8629 && flips == 30
else
  raise "mismatch: #{checksum}, #{flips}" unless flips > 0
end
puts "RESULT ruby_fannkuch #{checksum} #{flips}"
