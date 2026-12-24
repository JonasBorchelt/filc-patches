#!/usr/bin/env ruby
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# frozen_string_literal: true

src_path, dst_path, hung_log = ARGV
code = File.read(src_path)

helper = <<~RUBY
  $FILC_HUNG_LOG = #{hung_log.inspect}
  $FILC_HUNG_MUTEX = Mutex.new
  $FILC_TIMINGS_MUTEX = Mutex.new
  $FILC_TIMINGS = []

  def filc_record_timing(as, dt)
    $FILC_TIMINGS_MUTEX.synchronize { $FILC_TIMINGS << [dt, "\#{as.path}:\#{as.lineno}"] }
  end

  def filc_dump_hung_child(pid, loc, kind, timeout_s)
    $FILC_HUNG_MUTEX.synchronize do
      lines = []
      lines << "=== FILC HUNG CHILD DIAGNOSTIC (\#{kind} \#{loc} pid=\#{pid} timeout=\#{timeout_s}s utc=\#{Time.now.utc.strftime('%FT%T.%3NZ')}) ==="
      begin
        cmd = File.binread("/proc/\#{pid}/cmdline").tr("\\0", " ").strip
        lines << "cmdline: \#{cmd}"
      rescue => e
        lines << "cmdline: <err: \#{e.class}: \#{e.message}>"
      end
      begin
        lines << "wchan: \#{File.read("/proc/\#{pid}/wchan").strip}"
      rescue => e
        lines << "wchan: <err: \#{e.class}>"
      end
      begin
        st = File.readlines("/proc/\#{pid}/status").select { |l| l =~ /\\A(State|PPid|Threads|VmRSS|SigPnd|SigBlk|SigCgt):/ }
        lines.concat(st.map(&:strip))
      rescue => e
        lines << "status: <err: \#{e.class}>"
      end
      begin
        fds = Dir.children("/proc/\#{pid}/fd").sort_by(&:to_i)
        lines << "fd_count=\#{fds.length} fds=\#{fds.first(12).join(',')}"
      rescue => e
        lines << "fds: <err: \#{e.class}>"
      end
      if system("command -v gdb >/dev/null 2>&1")
        bt = IO.popen(["timeout", "15", "gdb", "-batch", "-ex", "thread apply all bt 20", "-p", pid.to_s], err: [:child, :out], &:read) rescue "<gdb failed>"
        lines << "--- gdb bt (pid=\#{pid}) ---"
        lines.concat(bt.to_s.lines.first(40).map(&:chomp))
      end
      lines << "=== END FILC HUNG CHILD DIAGNOSTIC ==="
      msg = lines.join("\\n") + "\\n"
      $stderr.write(msg)
      $stderr.flush
      File.open($FILC_HUNG_LOG, "a") { |f| f.write(msg) }
    end
  end

  at_exit do
    top = $FILC_TIMINGS_MUTEX.synchronize { $FILC_TIMINGS.sort_by { |dt, _| -dt }.first(10) }
    unless top.empty?
      $stdout.puts "bootstraptest top-10 slowest assertions: " + top.map { |dt, loc| "\#{loc}=\#{format('%.2fs', dt)}" }.join(", ")
    end
  end
RUBY

timings = code.include?("th.value if th.join(timeout)")
code = helper + "\n" + code

enter_pat = "        th.value if th.join(timeout)"
if code.include?(enter_pat)
  code = code.sub(enter_pat, <<~'RUBY'.chomp)
          if th.join(timeout)
            th.value
          else
            filc_dump_hung_child(pid, "#{self.path}:#{self.lineno}", "get_result_string", timeout)
            nil
          end
  RUBY
else
  # Ruby 4.0 returns a Timeout object on this path.
  timeout_result = '          Timeout.new("timed out after #{timeout} seconds")'
  raise "missing get_result_string timeout anchor in runner.rb" unless code.include?(timeout_result)
  code = code.sub(timeout_result, <<~'RUBY'.chomp)
            filc_dump_hung_child(pid, "#{self.path}:#{self.lineno}", "get_result_string", timeout)
            Timeout.new("timed out after #{timeout} seconds")
  RUBY
end

exit_pat = "      if !th.join(timeout)\n        Process.kill :KILL, pid\n        timeout_signaled = true\n      end"
raise "missing assert_normal_exit timeout anchor in runner.rb" unless code.include?(exit_pat)
code = code.sub(exit_pat, <<~'RUBY'.chomp)
      if !th.join(timeout)
        filc_dump_hung_child(pid, "#{as.path}:#{as.lineno}", "assert_normal_exit", timeout)
        Process.kill :KILL, pid
        timeout_signaled = true
      end
RUBY

if timings
  call_pat = "      while as = aq.pop\n        as.call\n        rq << as\n      end"
  raise "missing concurrent_exec_test anchor in runner.rb" unless code.include?(call_pat)
  code = code.sub(call_pat, <<~'RUBY'.chomp)
        while as = aq.pop
          _t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          as.call
          filc_record_timing(as, Process.clock_gettime(Process::CLOCK_MONOTONIC) - _t0)
          rq << as
        end
  RUBY
end

File.write(dst_path, code)
