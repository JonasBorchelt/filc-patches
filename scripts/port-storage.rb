#!/usr/bin/env ruby
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"

module PortStorage
  MIB = 1024 * 1024
  SLOTS = 5
  BAND = 64
  MAX_TREE = 2816
  LOG_MIB = 64
  PACKAGE_MIB = 1024
  TMP_MIB = 2048
  PANIC_MIB = 256
  HEADROOM_BYTES = 4_000_000_000
  PROFILE = File.expand_path("../ports/storage.json", __dir__)

  module_function

  def measurements(entries, field)
    peaks = {}
    entries.each do |measurement|
      runs = measurement.fetch("runs")
      unless measurement.fetch("commit").match?(/\A[0-9a-f]{40}\z/) &&
             runs.any? && runs.all? { |run| run.is_a?(Integer) && run.positive? }
        raise "missing storage measurement provenance"
      end

      measurement.fetch(field).each do |port, peak|
        unless port.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.+-]*\z/) && peak.is_a?(Integer) && peak.positive?
          raise "invalid storage measurement for #{port}"
        end
        peaks[port] = [peaks.fetch(port, 0), peak].max
      end
    end

    peaks
  end

  def limits(profile)
    peaks = measurements(profile.fetch("build_trees"), "peak_bytes")
    peaks.each_with_object({}) do |(port, peak), result|
      mib = (2 * peak + BAND * MIB - 1) / (BAND * MIB) * BAND
      result[port] = mib if mib <= MAX_TREE
    end
  end

  def package_tmp(root, slot, port, writes)
    bytes = writes[port]
    if bytes && bytes <= PACKAGE_MIB * MIB
      [File.join(root, "ports-package-tmp", slot.to_s), "ram"]
    else
      # One package at a time uses a slot. Tests create sockets below this path.
      path = File.join(root, "ports-package-#{slot}")
      FileUtils.rm_rf(path)
      Dir.mkdir(path, 0o700)
      [path, "disk"]
    end
  end

  def mounts(trees)
    paths = trees.sort_by(&:first).to_h { |port, mib| ["ports-build/#{port}", [mib, "exec"]] }
    SLOTS.times do |slot|
      paths["ports-logs-live/#{slot}"] = [LOG_MIB, "noexec"]
      paths["ports-package-tmp/#{slot}"] = [PACKAGE_MIB, "exec"]
    end
    paths["/tmp"] = [TMP_MIB, "exec,mode=1777"]
    paths["/var/filc/panics"] = [PANIC_MIB, "noexec,mode=1777"]
    paths
  end

  def available_bytes
    kib = File.read("/proc/meminfo")[/^MemAvailable:\s+(\d+) kB$/, 1]
    raise "cannot read MemAvailable" unless kib

    available = Integer(kib) * 1024
    max = "/sys/fs/cgroup/memory.max"
    if File.file?(max) && (limit = File.read(max).strip) != "max"
      remaining = Integer(limit) - Integer(File.read("/sys/fs/cgroup/memory.current"))
      available = [available, remaining].min
    end
    available
  end

  def check_budget(profile, trees, slots:, jobs:, available:)
    compiler = profile.fetch("compiler")
    unless compiler && compiler["peak_bytes"].is_a?(Integer) && compiler["peak_bytes"].positive? &&
           compiler["run"].is_a?(Integer) && compiler["run"].positive? &&
           compiler["commit"].to_s.match?(/\A[0-9a-f]{40}\z/) &&
           compiler["utc"].to_s.match?(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/)
      raise "RAM profile requires a measured compiler peak with run, commit and UTC timestamp"
    end
    unless slots.between?(1, SLOTS) && jobs.positive? && jobs <= compiler.fetch("jobs")
      raise "RAM profile supports up to #{SLOTS} slots and #{compiler.fetch('jobs')} measured jobs"
    end

    trees_bytes = trees.values.max(slots).sum * MIB
    slots_bytes = slots * (LOG_MIB + PACKAGE_MIB) * MIB
    shared_bytes = (TMP_MIB + PANIC_MIB) * MIB
    reserve = slots_bytes + shared_bytes + compiler.fetch("peak_bytes")
    required = trees_bytes + reserve + HEADROOM_BYTES
    puts "PORT_STORAGE: tree_bytes=#{trees_bytes} slot_bytes=#{slots_bytes} shared_bytes=#{shared_bytes} " \
         "compiler_bytes=#{compiler.fetch('peak_bytes')} headroom_bytes=#{HEADROOM_BYTES} required_bytes=#{required} available_bytes=#{available}"
    raise "insufficient RAM for port builds: need #{required} bytes, available #{available}" if required >= available

    reserve + HEADROOM_BYTES
  end

  # Called under the scheduler lock. Count the full limits of active trees
  # conservatively, even if some pages are already reflected in MemAvailable.
  def next_ready(ready, trees, active, reserve, available: available_bytes)
    remaining = available - reserve - active.values.sum * MIB
    ready.index { |name| trees.fetch(name, 0) * MIB < remaining }
  end

  def check_mounts(root, trees)
    mounts(trees).each do |relative, (mib, mode)|
      shared = relative.start_with?("/")
      path = shared ? relative : File.join(root, relative)
      result, status = Open3.capture2("findmnt", "-rn", "-o", "FSTYPE,OPTIONS", "--mountpoint", path)
      type, options = result.split
      unless status.success? && type == "tmpfs" && options.to_s.split(",").include?("noexec") == mode.start_with?("noexec")
        raise "missing or incorrect tmpfs at #{path}"
      end
      size, status = Open3.capture2("df", "-B1", "--output=size", "--", path)
      unless status.success? && Integer(size.lines.last) == mib * MIB && (shared || Dir.empty?(path))
        raise "expected #{mib} MiB tmpfs at #{path} with an empty private mount"
      end
    end
  end

  def preflight(slots, jobs, root = nil)
    profile = JSON.parse(File.read(PROFILE))
    trees = limits(profile)
    reserve = check_budget(profile, trees, slots: slots, jobs: jobs, available: available_bytes)
    check_mounts(root, trees) if root
    writes = measurements(profile.fetch("package_writes"), "output_bytes")
    [trees, reserve, writes]
  end

  def append_log(log, line, disk_log)
    if disk_log && log.path != disk_log && log.pos + line.bytesize > LOG_MIB * MIB
      log.flush
      source = log.path
      FileUtils.copy_file(source, disk_log)
      log.reopen(disk_log, "a")
      File.unlink(source)
      puts "PORT_STORAGE: log=#{File.basename(disk_log)} storage=disk reason=live-log-limit"
    end
    log.write(line)
  end

  def report_usage(port, stage, log)
    usage, status = Open3.capture2("df", "-B1", "--output=used", "--", "/tmp")
    tmp = status.success? ? usage.lines.last.to_s.strip : "unavailable"
    puts "PORT_STORAGE: port=#{port} stage=#{stage} log_bytes=#{File.size(log)} shared_tmp_bytes=#{tmp}"
  end

  def storage_failure(output, directories)
    # A failed command may hide the write error or clean up its temporary
    # files. Check both its output and the mounts before releasing the slot.
    paths = directories + ["/tmp", "/var/filc/panics"]
    usage, status = Open3.capture2("df", "-B1", "--output=avail,iavail", "--", *paths)
    storage_diagnostic(output, paths, status.success? ? usage : "")
  end

  def storage_diagnostic(output, paths, usage)
    full = paths.zip(usage.lines.drop(1)).filter_map do |path, row|
      path if row.to_s.split.include?("0")
    end
    return "storage limit reached: tmpfs full (#{full.join(', ')})" unless full.empty?
    return unless output.match?(/No space left on device|\bENOSPC\b/i)

    "storage limit reached: ENOSPC while writing (filesystem unknown)"
  end

  def clear_mount(path)
    Dir.each_child(path) { |entry| FileUtils.remove_entry(File.join(path, entry)) }
  end

  def finish_slot(log, destination, directories)
    begin
      if log != destination && File.file?(log)
        FileUtils.copy_file(log, "#{destination}.part")
        File.rename("#{destination}.part", destination)
      end
    ensure
      errors = []
      directories.each do |dir|
        clear_mount(dir)
      rescue SystemCallError => e
        errors << e
      end
      raise errors.first unless errors.empty?
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    PortStorage.preflight(Integer(ENV.fetch("FILC_PORTS_PARALLEL", "5")), Integer(ENV.fetch("FILC_PORTS_JOBS", "20")), ARGV.first)
  rescue StandardError => e
    warn "PORT_STORAGE: #{e.message}"
    exit 1
  end
end
