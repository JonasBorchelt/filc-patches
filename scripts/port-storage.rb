#!/usr/bin/env ruby
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"

module PortStorage
  MIB = 1024 * 1024
  SLOTS = 5
  BAND = 64
  MAX_TREE = 512
  LOG_MIB = 64
  PACKAGE_MIB = 256
  PROFILE = File.expand_path("../ports/storage.json", __dir__)

  module_function

  def limits(profile)
    peaks = {}
    profile.fetch("build_trees").each do |measurement|
      runs = measurement.fetch("runs")
      unless measurement.fetch("commit").match?(/\A[0-9a-f]{40}\z/) &&
             runs.any? && runs.all? { |run| run.is_a?(Integer) && run.positive? }
        raise "missing build tree measurement provenance"
      end

      measurement.fetch("peak_bytes").each do |port, peak|
        unless port.match?(/\A[a-zA-Z0-9][a-zA-Z0-9_.+-]*\z/) && peak.is_a?(Integer) && peak.positive?
          raise "invalid build tree measurement for #{port}"
        end
        peaks[port] = [peaks.fetch(port, 0), peak].max
      end
    end

    peaks.each_with_object({}) do |(port, peak), result|
      mib = (2 * peak + BAND * MIB - 1) / (BAND * MIB) * BAND
      result[port] = mib if mib <= MAX_TREE
    end
  end

  def mounts(trees)
    paths = trees.sort_by(&:first).to_h { |port, mib| ["ports-build/#{port}", [mib, "exec"]] }
    SLOTS.times do |slot|
      paths["ports-logs-live/#{slot}"] = [LOG_MIB, "noexec"]
      paths["ports-package-tmp/#{slot}"] = [PACKAGE_MIB, "exec"]
    end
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

    trees_bytes = trees.values.max(SLOTS).sum * MIB
    slots_bytes = SLOTS * (LOG_MIB + PACKAGE_MIB) * MIB
    required = trees_bytes + slots_bytes + compiler.fetch("peak_bytes")
    puts "PORT_STORAGE: tree_bytes=#{trees_bytes} slot_bytes=#{slots_bytes} " \
         "compiler_bytes=#{compiler.fetch('peak_bytes')} required_bytes=#{required} available_bytes=#{available}"
    raise "insufficient RAM for port builds: need #{required} bytes, available #{available}" if required >= available
  end

  def check_mounts(root, trees)
    mounts(trees).each do |relative, (mib, mode)|
      path = File.join(root, relative)
      result, status = Open3.capture2("findmnt", "-rn", "-o", "FSTYPE,OPTIONS", "--mountpoint", path)
      type, options = result.split
      unless status.success? && type == "tmpfs" && options.to_s.split(",").include?("noexec") == (mode == "noexec")
        raise "missing or incorrect tmpfs at #{path}"
      end
      size, status = Open3.capture2("df", "-B1", "--output=size", "--", path)
      unless status.success? && Integer(size.lines.last) == mib * MIB && Dir.empty?(path)
        raise "expected empty #{mib} MiB tmpfs at #{path}"
      end
    end
  end

  def preflight(slots, jobs, root = nil)
    profile = JSON.parse(File.read(PROFILE))
    trees = limits(profile)
    check_budget(profile, trees, slots: slots, jobs: jobs, available: available_bytes)
    check_mounts(root, trees) if root
    trees
  end

  def clear_mount(path)
    Dir.each_child(path) { |entry| FileUtils.remove_entry(File.join(path, entry)) }
  end

  def finish_slot(log, destination, directories)
    begin
      if File.file?(log)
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
    PortStorage.preflight(Integer(ENV.fetch("FILC_PORTS_PARALLEL", "5")), Integer(ENV.fetch("FILC_PORTS_JOBS", "20")))
  rescue StandardError => e
    warn "PORT_STORAGE: #{e.message}"
    exit 1
  end
end
