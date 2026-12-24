#!/usr/bin/env ruby
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# frozen_string_literal: true

require "find"
require "open3"
require "rbconfig"
require "set"

module PortTestPreparation
  module_function

  def host_files(tools, path)
    names = %w[sh bash env timeout make cat grep sed awk cut head tail sort tr
               tee find xargs cmp diff readlink dirname basename mktemp rm mkdir
               cp mv chmod ln ls stat file tar gzip xz date sleep]
    names.concat(tools.split)
    names.concat([RbConfig.ruby, ENV.fetch("HOST_PYTHON3", "/usr/bin/python3"),
                  ENV.fetch("HOST_PERL", "/usr/bin/perl")])
    search = path.split(File::PATH_SEPARATOR)
    names.filter_map do |name|
      candidates = name.include?("/") ? [name] : search.map { |dir| File.join(dir, name) }
      candidates.find { |file| File.file?(file) && File.executable?(file) }
    end
  end

  def sync_filesystems(paths)
    paths.uniq { |path| File.stat(path).dev }.each do |path|
      type, err, status = Open3.capture3("/usr/bin/findmnt", "-rn", "-o", "FSTYPE", "--target", path)
      raise "cannot determine filesystem for #{path}: #{err.strip}" unless status.success? && !type.strip.empty?
      next if type.strip == "tmpfs"

      _, err, status = Open3.capture3("/usr/bin/sync", "-f", "--", path)
      raise "sync failed for #{path}: #{err.strip}" unless status.success?
    end
  end

  def prepare(prefix, build_dir, port, stage, tools, path, extra_files = [])
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    seen = Set.new
    files = []
    prefix = File.realpath(prefix)
    Find.find(prefix, ignore_error: false) do |file|
      stat = File.lstat(file)
      if stat.file? && seen.add?([stat.dev, stat.ino])
        files << file
      end
    end

    raise "empty test prefix: #{prefix}" if files.empty?
    paths = [prefix]
    paths << File.realpath(build_dir) if build_dir && File.directory?(build_dir)
    sync_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    sync_filesystems(paths)
    read_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    prefix_files = files.size
    host_files(tools, path).concat(extra_files).each do |file|
      next unless File.file?(file)
      stat = File.stat(file)
      files << file if seen.add?([stat.dev, stat.ino])
    end

    bytes = 0
    buffer = +"".b
    files.each do |file|
      File.open(file, "rb") do |io|
        bytes += buffer.bytesize while io.read(1024 * 1024, buffer)
      end
    end
    finish = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    sync_ms = ((read_start - sync_start) * 1000).round
    read_ms = ((finish - read_start) * 1000).round
    elapsed = finish - start
    puts "FILC_TEST_PREPARE: port=#{port} stage=#{stage} prefix_files=#{prefix_files} " \
         "host_files=#{files.size - prefix_files} bytes=#{bytes} sync_ms=#{sync_ms} read_ms=#{read_ms} duration_ms=#{(elapsed * 1000).round}"
    $stdout.flush
  end
end

if $PROGRAM_NAME == __FILE__
  prefix, build_dir, port, stage, tools, *extra = ARGV
  PortTestPreparation.prepare(prefix, build_dir, port, stage, tools, ENV.fetch("PATH"), extra)
end
