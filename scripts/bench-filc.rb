#!/usr/bin/env ruby
# frozen_string_literal: true

# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
#
# Reproducible Fil-C vs. host-clang benchmark runner for filc-patches.
#
# Measures 7 groups (alloc, gc, pointer, compute, strings, interpreters, memory)
# on pinned CPUs (taskset), 1 warmup + 5 interleaved AB/BA repetitions, capturing
# wall time, CPU time (utime + stime), Peak-RSS (wait4 ru_maxrss), and GC pause
# latency percentiles. Appends versioned run records to JSON without overwriting.

require "digest"
require "etc"
require "fileutils"
require "find"
require "json"
require "open3"
require "optparse"
require "shellwords"
require "time"
require "tmpdir"

module FilcBench
  SCHEMA_VERSION = 1
  TIMING_GROUPS = %w[alloc gc pointer compute strings interpreters].freeze
  ALL_GROUPS = (TIMING_GROUPS + %w[memory]).freeze
  DEFAULT_CPUS = "0-3"
  DEFAULT_REPS = 5
  DEFAULT_BASELINE = "0.1.10"
  INTERPRETER_PORTS = %w[lua python ruby4.0 php8.5].freeze
  INTERPRETER_PORT_FP_KEYS = %w[VERSION UPSTREAM_URL UPSTREAM_SHA256 EXTRACT_DIR].freeze
  ELF_MAGIC = "\x7fELF".b.freeze

  class BenchmarkError < StandardError; end

  module_function

  def elf_file?(path)
    return false unless File.file?(path) && File.readable?(path)

    File.open(path, "rb") { |f| f.read(4) == ELF_MAGIC }
  rescue SystemCallError
    false
  end

  # Collect unique real paths of all ELF executables and shared libraries across
  # the Fil-C toolchain runtime/install dirs, both sides' interpreter prefixes,
  # and compiled workload binaries. Used by FILC_BENCH_PREWARM_PAGECACHE=1 so
  # both arms start timed measurements with an identical warm OS page cache.
  def collect_prewarm_targets(tc_info: nil, specs: [], extra_roots: [])
    candidates = []
    if tc_info.is_a?(Hash)
      %w[pizfix interp_pizfix].each { |k| candidates << tc_info[k] if tc_info[k] }
      if tc_info["toolchain_dir"]
        candidates << File.join(tc_info["toolchain_dir"], "bin")
        candidates << File.join(tc_info["toolchain_dir"], "lib")
      end
    end

    Array(specs).each do |spec|
      next unless spec.is_a?(Hash)

      Array(spec["prewarm_roots"]).each { |r| candidates << r }
      %w[filc_cmd clang_cmd].each do |k|
        cmd = spec[k]
        candidates << cmd.first if cmd.is_a?(Array) && !cmd.empty?
      end
      %w[filc_env clang_env].each do |k|
        env = spec[k]
        next unless env.is_a?(Hash) && env["LD_LIBRARY_PATH"]

        env["LD_LIBRARY_PATH"].split(":").each { |d| candidates << d unless d.empty? }
      end
    end

    Array(extra_roots).each { |r| candidates << r }

    seen = {}
    targets = []
    add_file = lambda do |p|
      begin
        real = File.realpath(p)
      rescue SystemCallError
        return
      end
      return if seen[real]

      seen[real] = true
      targets << real if elf_file?(real)
    end

    seen_dirs = {}
    candidates.compact.uniq.each do |entry|
      next if entry.to_s.empty? || !File.exist?(entry)

      begin
        real = File.realpath(entry)
      rescue SystemCallError
        next
      end

      if File.directory?(real)
        next if seen_dirs[real]

        seen_dirs[real] = true
        Find.find(real) do |sub|
          next if File.directory?(sub)

          add_file.call(sub)
        end
      else
        add_file.call(real)
      end
    end

    targets.sort
  end

  def prewarm_pagecache!(paths, chunk_bytes: 1 << 20)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    files_read = 0
    bytes_read = 0
    buf = String.new(capacity: chunk_bytes)
    Array(paths).each do |path|
      next unless File.file?(path) && File.readable?(path)

      File.open(path, "rb") do |f|
        while (chunk = f.read(chunk_bytes, buf))
          bytes_read += chunk.bytesize
        end
      end
      files_read += 1
    end
    duration_s = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(4)
    {
      "enabled" => true,
      "scope" => "elf_and_shared_libraries",
      "files_read" => files_read,
      "bytes_read" => bytes_read,
      "duration_s" => duration_s
    }
  end

  def sha256_file(path)
    Digest::SHA256.file(path).hexdigest
  end

  def sha256_string(str)
    Digest::SHA256.hexdigest(str)
  end

  def median(values)
    raise BenchmarkError, "median requires at least one value" if values.empty?

    sorted = values.map(&:to_f).sort
    mid = sorted.length / 2
    sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
  end

  def geomean(values)
    raise BenchmarkError, "geomean requires positive values" if values.empty? || values.any? { |v| v.to_f <= 0.0 }

    Math.exp(values.sum { |v| Math.log(v.to_f) } / values.length.to_f)
  end

  def summarize_samples(values, precision: 6)
    floats = values.map(&:to_f)
    med = median(floats)
    lo = floats.min
    hi = floats.max
    {
      "raw" => floats.map { |v| v.round(precision) },
      "median" => med.round(precision),
      "min" => lo.round(precision),
      "max" => hi.round(precision),
      "span" => (hi - lo).round(precision)
    }
  end

  def summarize_int_samples(values)
    ints = values.map(&:to_i)
    med = median(ints)
    lo = ints.min
    hi = ints.max
    {
      "raw" => ints,
      "median" => med.round(1),
      "min" => lo,
      "max" => hi,
      "span" => hi - lo
    }
  end

  def compute_overhead_index(version_factor, baseline_factor)
    return nil if version_factor.nil? || baseline_factor.nil? || baseline_factor.to_f <= 0.0

    (100.0 * (version_factor.to_f / baseline_factor.to_f)).round(2)
  end

  def normalize_stdout(raw_stdout, mode: :exact)
    lines = raw_stdout.to_s.gsub("\r\n", "\n").split("\n")
    case mode
    when :exact
      lines.join("\n")
    when :deltablue
      lines.map { |l| l.sub(/\t[0-9]+(?:\.[0-9]+)?ms\z/, "\t<TIME_MS>") }.join("\n")
    when :nbody_simd
      lines.reject { |l| l.match?(/\Ar = 0x[0-9a-fA-F]+\z/) }.join("\n")
    when :gc_pause
      lines.reject { |l| l.start_with?("GC_PAUSE_US ") }.join("\n")
    else
      raise BenchmarkError, "unknown stdout normalization mode: #{mode.inspect}"
    end
  end

  def parse_gc_pause_line(raw_stdout)
    line = raw_stdout.to_s.lines.find { |l| l.start_with?("GC_PAUSE_US ") }
    raise BenchmarkError, "missing GC_PAUSE_US line in gc_pause_latency output" unless line

    fields = {}
    line.strip.split(/\s+/)[1..].each do |tok|
      k, v = tok.split("=", 2)
      next unless k && v

      fields[k] = k == "batches" ? Integer(v, 10) : Float(v)
    end
    required = %w[p50 p95 p99 p999 max batches]
    missing = required - fields.keys
    raise BenchmarkError, "incomplete GC_PAUSE_US metrics (missing #{missing.join(', ')})" unless missing.empty?

    {
      "p50_us" => fields["p50"],
      "p95_us" => fields["p95"],
      "p99_us" => fields["p99"],
      "p999_us" => fields["p999"],
      "max_us" => fields["max"],
      "batches" => fields["batches"]
    }
  end

  def check_for_filc_panic!(stderr_text, label, panic_dir: nil, version: nil)
    text = stderr_text.to_s
    return unless text.match?(/filc safety error|filc panic|pas_panic/i)

    saved_path = nil
    if panic_dir && !panic_dir.to_s.empty?
      FileUtils.mkdir_p(panic_dir)
      safe_lbl = label.to_s.gsub(/[^A-Za-z0-9._-]+/, "_").gsub(/\A_+|_+\z/, "")
      ver_pfx = version && !version.to_s.empty? ? "#{version}-" : ""
      stamp = Time.now.utc.strftime("%Y%m%dT%H%M%SZ")
      saved_path = File.join(panic_dir, "panic-#{ver_pfx}#{safe_lbl}-#{stamp}.stderr.log")
      File.write(saved_path, text, encoding: "UTF-8")
    end

    lines = text.lines
    preview = lines.first(40).join
    note = if saved_path
             " (full stderr saved to #{saved_path}, #{lines.length} lines)"
           else
             " (#{lines.length} lines)"
           end
    raise BenchmarkError, "Fil-C runtime panic detected in #{label}#{note}:\n#{preview}"
  end

  @error_log_dir = nil

  def self.error_log_dir
    @error_log_dir
  end

  def self.error_log_dir=(dir)
    @error_log_dir = dir
  end

  ERROR_LINE_RE = /(?:\berror:|\bError\b|\bfatal:|\bFAILED\b|cannot stat|No such file|undefined symbol|filc safety error|filc panic|\*\*\*)/i

  def extract_error_lines(stdout_text, stderr_text, limit: 30)
    matches = []
    [["stderr", stderr_text], ["stdout", stdout_text]].each do |stream, raw|
      raw.to_s.each_line do |line|
        next unless ERROR_LINE_RE.match?(line)

        matches << "[#{stream}] #{line.rstrip}"
        break if matches.length >= limit
      end
      break if matches.length >= limit
    end
    matches
  end

  def tail_lines_text(text, max_lines: 25)
    lines = text.to_s.lines
    lines.length > max_lines ? lines.last(max_lines).join : lines.join
  end

  def run_cmd!(cmd, env: {}, chdir: nil, label: nil, log_dir: nil)
    opts = {}
    opts[:chdir] = chdir if chdir
    stdout, stderr, status = Open3.capture3(env, *cmd, **opts)
    return [stdout, stderr] if status.success?

    tag = label || cmd.join(" ")
    dest_dir = log_dir || FilcBench.error_log_dir
    saved_path = nil
    if dest_dir && !dest_dir.to_s.empty?
      FileUtils.mkdir_p(dest_dir)
      safe_tag = tag.to_s.gsub(/[^A-Za-z0-9._-]+/, "_").gsub(/\A_+|_+\z/, "")[0, 64]
      stamp = Time.now.utc.strftime("%Y%m%dT%H%M%SZ")
      saved_path = File.join(dest_dir, "cmdfail-#{safe_tag}-#{stamp}-#{Process.pid}.log")
      File.write(
        saved_path,
        "COMMAND: #{cmd.join(' ')}\nCHDIR: #{chdir || Dir.pwd}\nEXIT: #{status.exitstatus}\n" \
        "=== STDERR (#{stderr.bytesize} bytes) ===\n#{stderr}\n" \
        "=== STDOUT (#{stdout.bytesize} bytes) ===\n#{stdout}\n",
        encoding: "UTF-8"
      )
    end

    err_lines = extract_error_lines(stdout, stderr, limit: 30)
    parts = ["command failed (#{tag}, rc=#{status.exitstatus})"]
    parts[0] += " [full log: #{saved_path}]" if saved_path
    unless err_lines.empty?
      parts << "--- FIRST ERROR LINES ---\n#{err_lines.join("\n")}"
    end
    stderr_tail = tail_lines_text(stderr, max_lines: 25)
    stdout_tail = tail_lines_text(stdout, max_lines: 25)
    parts << "--- STDERR TAIL (#{stderr.bytesize}B) ---\n#{stderr_tail}" unless stderr_tail.strip.empty?
    parts << "--- STDOUT TAIL (#{stdout.bytesize}B) ---\n#{stdout_tail}" unless stdout_tail.strip.empty?
    raise BenchmarkError, parts.join("\n")
  end

  def compile_measure_exec(repo_root, host_clang, work_dir)
    src = File.join(repo_root, "benchmarks", "runner", "measure_exec.c")
    bin = File.join(work_dir, "measure_exec")
    FileUtils.mkdir_p(work_dir)
    run_cmd!([host_clang, "-O2", "-Wall", "-Wextra", "-Werror", src, "-o", bin], label: "compile measure_exec")
    bin
  end

  def measure_once(measure_bin:, cmd:, env: {}, cpus: nil, use_taskset: true, tmp_dir:)
    metrics_path = File.join(tmp_dir, "metrics_#{Process.pid}_#{rand(1_000_000_000)}.json")
    full_cmd = []
    if use_taskset
      raise BenchmarkError, "taskset CPU spec must be non-empty" if cpus.nil? || cpus.strip.empty?

      full_cmd.concat(["taskset", "-c", cpus.strip])
    end
    full_cmd.concat([measure_bin, metrics_path, "--"])
    full_cmd.concat(cmd)

    stdout, stderr, status = Open3.capture3(env, *full_cmd)
    unless File.exist?(metrics_path)
      raise BenchmarkError,
            "measure_exec failed to emit metrics (rc=#{status.exitstatus}, cmd=#{full_cmd.join(' ')}): #{stderr}"
    end

    metrics = JSON.parse(File.read(metrics_path, encoding: "UTF-8"))
    File.delete(metrics_path) if File.exist?(metrics_path)
    metrics["stdout"] = stdout
    metrics["stderr"] = stderr
    metrics["wrapper_rc"] = status.exitstatus
    metrics
  end

  def interleaved_order(rep_index)
    rep_index.even? ? %w[filc clang] : %w[clang filc]
  end

  def extract_output_stream(stdout_text, stderr_text, stream_key)
    stream_key.to_sym == :stderr ? stderr_text.to_s : stdout_text.to_s
  end

  def measure_workload(spec, measure_bin:, reps:, cpus:, use_taskset:, tmp_dir:, panic_dir: nil, version: nil)
    name = spec.fetch("name")
    norm_mode = (spec["stdout_mode"] || :exact).to_sym
    out_stream = (spec["output_stream"] || :stdout).to_sym
    parse_gc = spec["parse_gc_pause"] == true

    # 1 unmeasured warmup per side with strict correctness check
    warmup_out = {}
    %w[filc clang].each do |side|
      m = measure_once(
        measure_bin: measure_bin,
        cmd: spec.fetch("#{side}_cmd"),
        env: spec.fetch("#{side}_env", {}),
        cpus: cpus,
        use_taskset: use_taskset,
        tmp_dir: tmp_dir
      )
      if side == "filc"
        check_for_filc_panic!(m["stderr"], "#{name} [#{side} warmup]", panic_dir: panic_dir, version: version)
      end
      unless m["exit_code"] == 0
        raise BenchmarkError,
              "workload #{name} [#{side} warmup] failed with exit_code=#{m['exit_code']}:\n#{m['stderr'].to_s.lines.first(40).join}"
      end
      raw_out = extract_output_stream(m["stdout"], m["stderr"], out_stream)
      warmup_out[side] = normalize_stdout(raw_out, mode: norm_mode)
    end
    if warmup_out["filc"].strip.empty? || warmup_out["clang"].strip.empty?
      raise BenchmarkError,
            "empty #{out_stream} output in #{name} warmup (filc=#{warmup_out['filc'].bytesize}B, clang=#{warmup_out['clang'].bytesize}B)"
    end
    if warmup_out["filc"] != warmup_out["clang"]
      raise BenchmarkError,
            "checksum/#{out_stream} mismatch in #{name} warmup:\n--- filc ---\n#{warmup_out['filc']}\n--- clang ---\n#{warmup_out['clang']}"
    end
    expected_norm = warmup_out["clang"]

    # Measured interleaved AB/BA repetitions
    samples = {
      "filc" => { "wall_s" => [], "cpu_s" => [], "peak_rss_kib" => [], "gc_pause" => [] },
      "clang" => { "wall_s" => [], "cpu_s" => [], "peak_rss_kib" => [], "gc_pause" => [] }
    }

    reps.times do |rep|
      interleaved_order(rep).each do |side|
        m = measure_once(
          measure_bin: measure_bin,
          cmd: spec.fetch("#{side}_cmd"),
          env: spec.fetch("#{side}_env", {}),
          cpus: cpus,
          use_taskset: use_taskset,
          tmp_dir: tmp_dir
        )
        if side == "filc"
          check_for_filc_panic!(m["stderr"], "#{name} [#{side} rep #{rep + 1}]", panic_dir: panic_dir, version: version)
        end
        unless m["exit_code"] == 0
          raise BenchmarkError,
                "workload #{name} [#{side} rep #{rep + 1}] failed with exit_code=#{m['exit_code']}:\n#{m['stderr'].to_s.lines.first(40).join}"
        end
        raw_out = extract_output_stream(m["stdout"], m["stderr"], out_stream)
        norm = normalize_stdout(raw_out, mode: norm_mode)
        if norm != expected_norm
          raise BenchmarkError,
                "checksum/#{out_stream} mismatch in #{name} [#{side} rep #{rep + 1}]:\n--- actual ---\n#{norm}\n--- expected ---\n#{expected_norm}"
        end

        samples[side]["wall_s"] << m.fetch("wall_s").to_f
        samples[side]["cpu_s"] << m.fetch("cpu_s").to_f
        samples[side]["peak_rss_kib"] << m.fetch("peak_rss_kib").to_i
        samples[side]["gc_pause"] << parse_gc_pause_line(m["stdout"]) if parse_gc
      end
    end

    filc_wall = summarize_samples(samples["filc"]["wall_s"])
    clang_wall = summarize_samples(samples["clang"]["wall_s"])
    filc_cpu = summarize_samples(samples["filc"]["cpu_s"])
    clang_cpu = summarize_samples(samples["clang"]["cpu_s"])
    filc_rss = summarize_int_samples(samples["filc"]["peak_rss_kib"])
    clang_rss = summarize_int_samples(samples["clang"]["peak_rss_kib"])

    wall_ratio = clang_wall["median"] > 0.0 ? (filc_wall["median"] / clang_wall["median"]).round(4) : nil
    cpu_ratio = clang_cpu["median"] > 0.0 ? (filc_cpu["median"] / clang_cpu["median"]).round(4) : nil
    rss_ratio = clang_rss["median"] > 0.0 ? (filc_rss["median"] / clang_rss["median"]).round(4) : nil

    result = {
      "name" => name,
      "group" => spec.fetch("group"),
      "source" => spec.fetch("source"),
      "compiler_flags" => spec["compiler_flags"],
      "build_flags" => spec["build_flags"],
      "checksum_sha256" => sha256_string(expected_norm),
      "filc" => {
        "wall_s" => filc_wall,
        "cpu_s" => filc_cpu,
        "peak_rss_kib" => filc_rss
      },
      "clang" => {
        "wall_s" => clang_wall,
        "cpu_s" => clang_cpu,
        "peak_rss_kib" => clang_rss
      },
      "ratio" => {
        "wall_time" => wall_ratio,
        "cpu_time" => cpu_ratio,
        "peak_rss" => rss_ratio
      }
    }
    if spec["exclude_rss_from_mean"] == true
      result["rss_excluded_from_mean"] = true
      result["rss_exclusion_reason"] = spec["rss_exclusion_reason"] if spec["rss_exclusion_reason"]
    end

    if parse_gc
      gc_out = {}
      %w[filc clang].each do |side|
        runs = samples[side]["gc_pause"]
        gc_out[side] = {
          "batches" => runs.first["batches"],
          "p50_us" => summarize_samples(runs.map { |r| r["p50_us"] }, precision: 3),
          "p95_us" => summarize_samples(runs.map { |r| r["p95_us"] }, precision: 3),
          "p99_us" => summarize_samples(runs.map { |r| r["p99_us"] }, precision: 3),
          "p999_us" => summarize_samples(runs.map { |r| r["p999_us"] }, precision: 3),
          "max_us" => summarize_samples(runs.map { |r| r["max_us"] }, precision: 3)
        }
      end
      gc_ratios = {}
      %w[p50_us p95_us p99_us p999_us max_us].each do |k|
        cmed = gc_out["clang"][k]["median"]
        fmed = gc_out["filc"][k]["median"]
        gc_ratios[k] = cmed > 0.0 ? (fmed / cmed).round(4) : nil
      end
      gc_out["ratio"] = gc_ratios
      result["gc_pause_us"] = gc_out
    end

    result
  end

  def aggregate_results(workload_results, baseline_info: nil, is_baseline: false, current_run_id: nil,
                        baseline_version: DEFAULT_BASELINE)
    groups = {}
    TIMING_GROUPS.each do |grp|
      items = workload_results.select { |w| w["group"] == grp }
      next if items.empty?

      wall_ratios = items.map { |w| w.dig("ratio", "wall_time") }.compact
      cpu_ratios = items.map { |w| w.dig("ratio", "cpu_time") }.compact
      rss_items = items.reject { |w| w["rss_excluded_from_mean"] == true }
      rss_source = rss_items.empty? ? items : rss_items
      rss_ratios = rss_source.map { |w| w.dig("ratio", "peak_rss") }.compact

      groups[grp] = {
        "workload_count" => items.length,
        "workloads" => items.map { |w| w["name"] },
        "wall_time_factor" => geomean(wall_ratios).round(4),
        "cpu_time_factor" => cpu_ratios.all?(&:positive?) ? geomean(cpu_ratios).round(4) : nil,
        "peak_rss_factor" => geomean(rss_ratios).round(4)
      }
    end

    rss_included = workload_results.reject { |w| w["rss_excluded_from_mean"] == true }
    rss_excluded = workload_results.select { |w| w["rss_excluded_from_mean"] == true }
    rss_pool = rss_included.empty? ? workload_results : rss_included
    all_rss = rss_pool.map { |w| w.dig("ratio", "peak_rss") }.compact
    memory_group = {
      "workload_count" => rss_pool.length,
      "peak_rss_factor" => geomean(all_rss).round(4),
      "per_workload_kib" => workload_results.each_with_object({}) do |w, acc|
        entry = {
          "filc_median_kib" => w.dig("filc", "peak_rss_kib", "median"),
          "clang_median_kib" => w.dig("clang", "peak_rss_kib", "median"),
          "ratio" => w.dig("ratio", "peak_rss")
        }
        entry["excluded_from_mean"] = true if w["rss_excluded_from_mean"] == true
        acc[w["name"]] = entry
      end
    }
    unless rss_excluded.empty?
      memory_group["excluded_workloads"] = rss_excluded.map do |w|
        { "name" => w["name"], "reason" => w["rss_exclusion_reason"] || "excluded from RSS mean" }
      end
    end
    groups["memory"] = memory_group

    present_timing_groups = TIMING_GROUPS.select { |g| groups.key?(g) }
    overall_wall = geomean(present_timing_groups.map { |g| groups[g]["wall_time_factor"] }).round(4)
    cpu_group_factors = present_timing_groups.map { |g| groups[g]["cpu_time_factor"] }.compact
    overall_cpu = cpu_group_factors.length == present_timing_groups.length ? geomean(cpu_group_factors).round(4) : nil
    overall_rss = groups["memory"]["peak_rss_factor"]

    if is_baseline
      eff_baseline = overall_wall
      overhead_index = 100.0
      reference_changed = false
      baseline_run_id = current_run_id
      mismatch_details = nil
    elsif baseline_info.nil?
      eff_baseline = nil
      overhead_index = nil
      reference_changed = false
      baseline_run_id = nil
      mismatch_details = nil
    elsif baseline_info["reference_changed"]
      eff_baseline = nil
      overhead_index = nil
      reference_changed = true
      baseline_run_id = baseline_info["baseline_run_id"]
      mismatch_details = baseline_info["mismatch_details"]
    else
      eff_baseline = baseline_info["wall_time_factor"]
      overhead_index = compute_overhead_index(overall_wall, eff_baseline)
      reference_changed = false
      baseline_run_id = baseline_info["baseline_run_id"]
      mismatch_details = nil
    end

    overall = {
      "weighting" => "equal_per_timing_group",
      "timing_groups_included" => present_timing_groups,
      "wall_time_factor" => overall_wall,
      "cpu_time_factor" => overall_cpu,
      "peak_rss_factor" => overall_rss,
      "overhead_index" => overhead_index,
      "overhead_index_direction" => "lower_is_better",
      "reference_changed" => reference_changed,
      "baseline_version" => baseline_version,
      "baseline_run_id" => baseline_run_id,
      "baseline_wall_time_factor" => eff_baseline
    }
    overall["reference_mismatch"] = mismatch_details if mismatch_details

    {
      "groups" => groups,
      "overall" => overall
    }
  end

  def canonical_json(obj)
    normalized = case obj
                 when Hash
                   obj.keys.map(&:to_s).sort.each_with_object({}) do |k, h|
                     v = obj.key?(k) ? obj[k] : obj[k.to_sym]
                     h[k] = canonical_json_obj(v)
                   end
                 else
                   canonical_json_obj(obj)
                 end
    JSON.generate(normalized)
  end

  def canonical_json_obj(obj)
    case obj
    when Hash
      obj.keys.map(&:to_s).sort.each_with_object({}) do |k, h|
        v = obj.key?(k) ? obj[k] : obj[k.to_sym]
        h[k] = canonical_json_obj(v)
      end
    when Array
      obj.map { |e| canonical_json_obj(e) }
    when Symbol
      obj.to_s
    else
      obj
    end
  end

  def compute_reference_fingerprint(repo_root:, host_clang_ver:, container_image:, selected_groups: TIMING_GROUPS)
    norm_path = ->(s) { s.to_s.delete_prefix("#{repo_root}/").delete_prefix("/__UP__/") }

    c_parts = []
    %w[
      benchmarks/UPSTREAM_PINS.json
      benchmarks/runner/measure_exec.c
      benchmarks/runner/compat/stdfil.h
    ].each do |rel|
      full = File.join(repo_root, rel)
      raise BenchmarkError, "missing benchmark file for reference fingerprint: #{rel}" unless File.file?(full)

      c_parts << "file:#{rel}=#{sha256_file(full)}"
    end
    Dir.glob(File.join(repo_root, "benchmarks", "src", "**", "*")).sort.each do |f|
      next unless File.file?(f)

      rel = f.delete_prefix("#{repo_root}/")
      c_parts << "src:#{rel}=#{sha256_file(f)}"
    end
    c_defs = c_workload_definitions(repo_root, "/__UP__").map do |d|
      {
        "name" => d[:name],
        "group" => d[:group],
        "lang" => d[:lang].to_s,
        "source" => d[:source],
        "flags" => d[:flags].map(&norm_path),
        "args" => d[:args].map(&norm_path),
        "mode" => (d[:mode] || :exact).to_s,
        "output_stream" => (d[:output_stream] || :stdout).to_s,
        "exclude_rss_from_mean" => d[:exclude_rss_from_mean] == true
      }
    end
    c_parts << "c_defs=#{canonical_json(c_defs)}"
    c_workloads_sha = sha256_string(c_parts.join("\n"))

    interp_build_parts = [
      "summary=#{canonical_json(interpreter_build_flags_summary(repo_root))}"
    ]
    INTERPRETER_PORTS.each do |pname|
      pdir = File.join(repo_root, "ports", pname)
      pfile = File.join(pdir, "PORT")
      if File.file?(pfile)
        meta = parse_port_header_kv(pfile)
        INTERPRETER_PORT_FP_KEYS.each do |key|
          interp_build_parts << "port:#{pname}:meta:#{key}=#{meta[key]}"
        end
      end
      patch_dir = File.join(pdir, "patches")
      next unless Dir.exist?(patch_dir)

      Dir.glob(File.join(patch_dir, "**", "*")).sort.each do |pf|
        next unless File.file?(pf)

        rel = pf.delete_prefix("#{pdir}/")
        interp_build_parts << "port:#{pname}:#{rel}=#{sha256_file(pf)}"
      end
    end
    interp_builds_sha = sha256_string(interp_build_parts.join("\n"))

    iw_parts = []
    Dir.glob(File.join(repo_root, "benchmarks", "workloads", "**", "*")).sort.each do |wf|
      next unless File.file?(wf)

      rel = wf.delete_prefix("#{repo_root}/")
      iw_parts << "workload:#{rel}=#{sha256_file(wf)}"
    end
    i_defs = interpreter_workload_definitions(repo_root, "/__UP__").map do |d|
      {
        "name" => d[:name],
        "port" => d[:port],
        "source" => d[:source],
        "script" => norm_path.call(d[:script]),
        "args" => d[:args].map(&norm_path)
      }
    end
    iw_parts << "interp_defs=#{canonical_json(i_defs)}"
    interp_workloads_sha = sha256_string(iw_parts.join("\n"))

    components = {
      "schema" => "reference-fingerprint-v2",
      "host_clang_version" => host_clang_ver.to_s,
      "container_image" => container_image.to_s,
      "groups" => selected_groups.map(&:to_s).sort,
      "c_workloads_sha256" => c_workloads_sha,
      "interpreter_builds_fp_v2" => interp_builds_sha,
      "interpreter_workloads_sha256" => interp_workloads_sha
    }
    {
      "fingerprint" => sha256_string(canonical_json(components)),
      "components" => components
    }
  end

  def read_baseline_reference(output_dir, baseline_version, current_host_clang_ver:, current_container_image:,
                              current_reference_fingerprint: nil)
    path = File.join(output_dir, "#{baseline_version}.json")
    return nil unless File.exist?(path)

    doc = JSON.parse(File.read(path, encoding: "UTF-8"))
    runs = doc["runs"]
    return nil unless runs.is_a?(Array) && !runs.empty?

    match = runs.reverse.find do |r|
      next false if r["comparable"] == false
      next false unless r.dig("machine", "host_clang_version").to_s == current_host_clang_ver.to_s
      next false unless r.dig("machine", "container_image").to_s == current_container_image.to_s

      if current_reference_fingerprint
        !r["reference_fingerprint"].to_s.empty? && r["reference_fingerprint"] == current_reference_fingerprint
      else
        true
      end
    end

    if match
      {
        "reference_changed" => false,
        "wall_time_factor" => match.dig("overall", "wall_time_factor"),
        "baseline_run_id" => match["run_id"] || "#{baseline_version}#r#{match['run_seq']}",
        "baseline_reference_fingerprint" => match["reference_fingerprint"],
        "mismatch_details" => nil
      }
    else
      latest = runs.last
      base_run_id = latest["run_id"] || "#{baseline_version}#r#{latest['run_seq']}"
      reason = if current_reference_fingerprint && latest["reference_fingerprint"].to_s.empty?
                 "no_baseline_run_with_reference_fingerprint"
               elsif current_reference_fingerprint && latest["reference_fingerprint"] != current_reference_fingerprint
                 "reference_fingerprint_mismatch"
               else
                 "host_clang_or_container_image_mismatch"
               end
      {
        "reference_changed" => true,
        "wall_time_factor" => nil,
        "baseline_run_id" => base_run_id,
        "baseline_reference_fingerprint" => latest["reference_fingerprint"],
        "mismatch_details" => {
          "reason" => reason,
          "baseline_reference_fingerprint" => latest["reference_fingerprint"],
          "current_reference_fingerprint" => current_reference_fingerprint,
          "baseline_host_clang_version" => latest.dig("machine", "host_clang_version"),
          "current_host_clang_version" => current_host_clang_ver,
          "baseline_container_image" => latest.dig("machine", "container_image"),
          "current_container_image" => current_container_image
        }
      }
    end
  end

  def read_baseline_wall_factor(output_dir, baseline_version, current_host_clang_ver: nil, current_container_image: nil,
                                current_reference_fingerprint: nil)
    if current_host_clang_ver.nil? && current_container_image.nil? && current_reference_fingerprint.nil?
      path = File.join(output_dir, "#{baseline_version}.json")
      return nil unless File.exist?(path)

      doc = JSON.parse(File.read(path, encoding: "UTF-8"))
      runs = doc["runs"]
      return nil unless runs.is_a?(Array) && !runs.empty?

      comparable = runs.reverse.find { |r| r["comparable"] != false }
      return (comparable || runs.last).dig("overall", "wall_time_factor")
    end

    info = read_baseline_reference(
      output_dir,
      baseline_version,
      current_host_clang_ver: current_host_clang_ver,
      current_container_image: current_container_image,
      current_reference_fingerprint: current_reference_fingerprint
    )
    return nil if info.nil? || info["reference_changed"]

    info["wall_time_factor"]
  end

  def non_comparable_reason_for_run(old_run, _current_fp = nil)
    ib = old_run["interpreter_builds"]
    has_legacy_port_schema = ib.is_a?(Hash) && ib.values.any? { |v| v.is_a?(Hash) && v.key?("filc_port") && !v.key?("filc_bench") }
    if has_legacy_port_schema
      "legacy_asymmetric_interpreter_build (pre-symmetric bench build, no reference_fingerprint)"
    elsif old_run["reference_fingerprint"].to_s.empty?
      "legacy_run_without_reference_fingerprint"
    end
  end

  def mark_non_comparable_in_doc!(doc, current_reference_fingerprint)
    return false if current_reference_fingerprint.nil? || current_reference_fingerprint.to_s.empty?
    return false unless doc.is_a?(Hash) && doc["runs"].is_a?(Array)

    changed = false
    doc["runs"].each do |r|
      reason = non_comparable_reason_for_run(r, current_reference_fingerprint)
      next unless reason

      if r["comparable"] != false || r["non_comparable_reason"].to_s.empty?
        r["comparable"] = false
        r["non_comparable_reason"] ||= reason
        changed = true
      end
    end
    changed
  end

  def mark_legacy_runs_non_comparable!(output_dir, current_reference_fingerprint:)
    return [] if current_reference_fingerprint.nil? || current_reference_fingerprint.to_s.empty? || !Dir.exist?(output_dir)

    updated_files = []
    Dir.glob(File.join(output_dir, "*.json")).sort.each do |out_path|
      base = File.basename(out_path, ".json")
      lock_path = File.join(output_dir, ".#{base}.lock")
      File.open(lock_path, File::CREAT | File::RDWR, 0o666) do |lockf|
        lockf.flock(File::LOCK_EX)
        next unless File.file?(out_path)

        doc = JSON.parse(File.read(out_path, encoding: "UTF-8"))
        next unless doc.is_a?(Hash) && doc["runs"].is_a?(Array)

        if mark_non_comparable_in_doc!(doc, current_reference_fingerprint)
          tmp_path = "#{out_path}.tmp.#{Process.pid}.#{rand(1_000_000)}"
          File.open(tmp_path, "w", encoding: "UTF-8") do |f|
            f.write(JSON.pretty_generate(doc) + "\n")
            f.fsync
          end
          File.rename(tmp_path, out_path)
          updated_files << out_path
        end
      end
    end
    updated_files
  end

  def append_versioned_json!(output_dir, version, run_record)
    FileUtils.mkdir_p(output_dir)
    lock_path = File.join(output_dir, ".#{version}.lock")
    out_path = File.join(output_dir, "#{version}.json")

    File.open(lock_path, File::CREAT | File::RDWR, 0o666) do |lockf|
      lockf.flock(File::LOCK_EX)
      doc = if File.exist?(out_path)
              parsed = JSON.parse(File.read(out_path, encoding: "UTF-8"))
              unless parsed["version"] == version && parsed["runs"].is_a?(Array)
                raise BenchmarkError, "corrupt existing benchmark JSON at #{out_path}"
              end

              parsed
            else
              {
                "schema_version" => SCHEMA_VERSION,
                "version" => version,
                "runs" => []
              }
            end

      current_fp = run_record["reference_fingerprint"]
      mark_non_comparable_in_doc!(doc, current_fp)

      seq = doc["runs"].length + 1
      stamped = run_record.merge("run_seq" => seq)
      stamped["comparable"] = true unless stamped.key?("comparable")
      doc["runs"] << stamped

      tmp_path = "#{out_path}.tmp.#{Process.pid}.#{rand(1_000_000)}"
      File.open(tmp_path, "w", encoding: "UTF-8") do |f|
        f.write(JSON.pretty_generate(doc) + "\n")
        f.fsync
      end
      File.rename(tmp_path, out_path)
      return [out_path, seq]
    end
  end

  def parse_port_header_kv(path)
    out = {}
    File.foreach(path, encoding: "UTF-8") do |line|
      line = line.strip
      next if line.empty? || line.start_with?("#")
      break if line.start_with?("port_") && line.include?("()")

      k, v = line.split("=", 2)
      next unless k && v

      out[k.strip] = v.strip.gsub(/\A["']|["']\z/, "")
    end
    out
  end

  def parse_kv_file(path)
    out = {}
    File.foreach(path, encoding: "UTF-8") do |line|
      line = line.strip
      next if line.empty? || line.start_with?("#")

      k, v = line.split("=", 2)
      next unless k && v

      out[k.strip] = v.strip.gsub(/\A"|"\z/, "")
    end
    out
  end

  def verify_and_extract_release!(release_dir, extract_root)
    raise BenchmarkError, "release directory not found: #{release_dir}" unless Dir.exist?(release_dir)

    prov_path = File.join(release_dir, "PROVENANCE")
    sums_path = File.join(release_dir, "SHA256SUMS")
    raise BenchmarkError, "missing PROVENANCE in #{release_dir}" unless File.exist?(prov_path)
    raise BenchmarkError, "missing SHA256SUMS in #{release_dir}" unless File.exist?(sums_path)

    prov = parse_kv_file(prov_path)
    archive_name = prov["ARCHIVE"]
    raise BenchmarkError, "PROVENANCE missing ARCHIVE field in #{release_dir}" if archive_name.nil? || archive_name.empty?

    archive_path = File.join(release_dir, archive_name)
    raise BenchmarkError, "release archive missing: #{archive_path}" unless File.exist?(archive_path)

    expected_sha = nil
    File.foreach(sums_path, encoding: "UTF-8") do |line|
      m = line.strip.match(/\A([0-9a-f]{64})\s+\*?(.+)\z/i)
      next unless m
      next unless File.basename(m[2]) == archive_name

      expected_sha = m[1].downcase
      break
    end
    raise BenchmarkError, "SHA256SUMS has no entry for #{archive_name}" unless expected_sha

    actual_sha = sha256_file(archive_path)
    unless actual_sha == expected_sha
      raise BenchmarkError, "release archive SHA-256 mismatch for #{archive_path}: actual=#{actual_sha} expected=#{expected_sha}"
    end

    FileUtils.rm_rf(extract_root)
    FileUtils.mkdir_p(extract_root)
    run_cmd!(["tar", "-xf", archive_path, "-C", extract_root], label: "extract release archive")

    top_dirs = Dir.children(extract_root).map { |c| File.join(extract_root, c) }.select { |p| Dir.exist?(p) }
    raise BenchmarkError, "release archive did not extract a single top-level directory" unless top_dirs.length == 1

    root = top_dirs.first
    manifest_path = File.join(root, "MANIFEST")
    raise BenchmarkError, "extracted release missing MANIFEST" unless File.exist?(manifest_path)

    File.foreach(manifest_path, encoding: "UTF-8") do |line|
      m = line.strip.match(/\A([0-9a-f]{64})\s+\*?(.+)\z/i)
      next unless m

      rel = m[2].sub(%r{\A\./}, "")
      file_path = File.join(root, rel)
      raise BenchmarkError, "MANIFEST entry missing: #{rel}" unless File.exist?(file_path)

      got = sha256_file(file_path)
      unless got == m[1].downcase
        raise BenchmarkError, "MANIFEST SHA-256 mismatch for #{rel}: actual=#{got} expected=#{m[1]}"
      end
    end

    setup_sh = File.join(root, "setup.sh")
    raise BenchmarkError, "extracted release missing setup.sh" unless File.executable?(setup_sh)

    run_cmd!([setup_sh], chdir: root, label: "release setup.sh")

    {
      "source" => "release",
      "release_dir" => release_dir,
      "archive_name" => archive_name,
      "toolchain_sha256" => actual_sha,
      "filc_commit" => prov["FILC_COMMIT"],
      "llvm_tag" => prov["LLVM_TAG"],
      "provenance" => prov,
      "pizfix" => File.join(root, "pizfix"),
      "clang" => File.join(root, "bin", "clang"),
      "clangxx" => File.join(root, "bin", "clang++"),
      "ar" => File.join(root, "bin", "llvm-ar"),
      "ranlib" => File.join(root, "bin", "llvm-ranlib"),
      "nm" => File.join(root, "bin", "llvm-nm")
    }
  end

  def describe_built_toolchain(tc_dir, repo_root)
    pizfix = File.join(tc_dir, "pizfix")
    bin_dir = File.exist?(File.join(tc_dir, "build", "bin", "clang")) ? File.join(tc_dir, "build", "bin") : File.join(tc_dir, "bin")
    clang = File.join(bin_dir, "clang")
    clangxx = File.join(bin_dir, "clang++")
    libpizlo = File.join(pizfix, "lib", "libpizlo.so")
    libc = File.join(pizfix, "lib", "libc.so")

    [clang, clangxx, libpizlo, libc].each do |req|
      raise BenchmarkError, "toolchain artifact missing: #{req}" unless File.exist?(req)
    end

    comp = {
      "clang" => sha256_file(clang),
      "libpizlo.so" => sha256_file(libpizlo),
      "libc.so" => sha256_file(libc)
    }
    combined = sha256_string(comp.sort.map { |k, v| "#{k}=#{v}\n" }.join)
    upstream = parse_kv_file(File.join(repo_root, "UPSTREAM"))

    {
      "source" => "build",
      "toolchain_dir" => tc_dir,
      "toolchain_sha256" => combined,
      "toolchain_components_sha256" => comp,
      "filc_commit" => upstream["FILC_COMMIT"],
      "llvm_tag" => upstream["LLVM_TAG"],
      "pizfix" => pizfix,
      "clang" => clang,
      "clangxx" => clangxx,
      "ar" => File.join(bin_dir, "llvm-ar"),
      "ranlib" => File.join(bin_dir, "llvm-ranlib"),
      "nm" => File.join(bin_dir, "llvm-nm")
    }
  end

  def filc_sysroot_cache_key(tc_info, container_image: "unknown")
    sha256_string("format=filc-sysroot-v1\ntoolchain_sha256=#{tc_info.fetch('toolchain_sha256')}\ncontainer_image=#{container_image}")[0, 16]
  end

  def ensure_filc_stable_sysroot!(tc_info, ref_cache_dir:, container_image: "unknown")
    key = filc_sysroot_cache_key(tc_info, container_image: container_image)
    root = File.join(ref_cache_dir, "filc-sysroot-#{key}")
    pizfix = File.join(root, "pizfix")
    marker = File.join(root, ".filc-sysroot-ready")

    FileUtils.mkdir_p(ref_cache_dir)
    lock_path = File.join(ref_cache_dir, ".filc-sysroot-#{key}.lock")
    File.open(lock_path, File::CREAT | File::RDWR, 0o666) do |lockf|
      lockf.flock(File::LOCK_EX)
      if File.exist?(marker) && Dir.exist?(File.join(pizfix, "lib"))
        return pizfix
      end

      FileUtils.rm_rf(root)
      FileUtils.mkdir_p(root)
      run_cmd!(["cp", "-a", tc_info.fetch("pizfix"), pizfix], label: "seed stable Fil-C sysroot")
      File.write(marker, "key=#{key}\ntoolchain_sha256=#{tc_info.fetch('toolchain_sha256')}\ncontainer_image=#{container_image}\n",
                 encoding: "UTF-8")
    end
    pizfix
  end

  def prepare_filc_interp_wrappers!(tc_info, cache_pizfix, wrapper_dir)
    FileUtils.rm_rf(wrapper_dir)
    FileUtils.mkdir_p(wrapper_dir)
    { "clang" => tc_info.fetch("clang"), "clang++" => tc_info.fetch("clangxx") }.each do |tool, real_cc|
      wpath = File.join(wrapper_dir, tool)
      script = <<~SH
        #!/bin/sh
        exec #{Shellwords.escape(real_cc)} --filc-resource-dir=#{Shellwords.escape(cache_pizfix)} "$@"
      SH
      File.write(wpath, script, encoding: "UTF-8")
      File.chmod(0o755, wpath)
    end
    real_bin_dir = File.dirname(tc_info.fetch("clang"))
    {
      "ld.lld" => File.join(real_bin_dir, "ld.lld"),
      "llvm-ar" => tc_info.fetch("ar"),
      "llvm-ranlib" => tc_info.fetch("ranlib"),
      "llvm-nm" => tc_info.fetch("nm")
    }.each do |tool, target|
      next unless File.exist?(target) || File.symlink?(target)

      File.symlink(target, File.join(wrapper_dir, tool))
    end
    wrapper_dir
  end

  def port_patch_files(repo_root, port_name)
    pdir = File.join(repo_root, "ports", port_name)
    series = File.join(pdir, "patches", "series")
    return [] unless File.file?(series)

    files = []
    File.foreach(series, encoding: "UTF-8") do |raw|
      line = raw.split("#", 2).first.to_s.strip
      next if line.empty?

      pfile = File.join(pdir, "patches", line)
      raise BenchmarkError, "missing patch file listed in #{series}: #{line}" unless File.file?(pfile)

      files << pfile
    end
    files
  end

  def apply_port_patches!(repo_root, port_name, src_dir)
    port_patch_files(repo_root, port_name).each do |pfile|
      run_cmd!(
        ["patch", "-p1", "--batch", "--forward", "-i", pfile],
        chdir: src_dir,
        label: "apply #{port_name} patch #{File.basename(pfile)}"
      )
    end
  end

  def fetch_and_verify_upstream_benchmarks!(repo_root, work_dir, src_cache_dir)
    pins_path = File.join(repo_root, "benchmarks", "UPSTREAM_PINS.json")
    pins = JSON.parse(File.read(pins_path, encoding: "UTF-8"))
    repo_url = pins.fetch("filc_repo")
    commit = pins.fetch("filc_commit")
    files = pins.fetch("files")

    up_dir = File.join(work_dir, "upstream-benchmarks")
    unless Dir.exist?(File.join(up_dir, ".git"))
      FileUtils.mkdir_p(up_dir)
      run_cmd!(["git", "init", "-q", up_dir], label: "git init upstream-benchmarks")
      run_cmd!(["git", "-C", up_dir, "remote", "add", "origin", repo_url], label: "git remote add upstream-benchmarks")
    end

    cache_repo = src_cache_dir && File.join(src_cache_dir, "fil-c.git")
    if cache_repo && Dir.exist?(cache_repo)
      _, _, st = Open3.capture3("git", "-c", "safe.directory=*", "-C", cache_repo, "config", "--get-regexp",
                                '^(extensions\.partialclone|remote\..*\.promisor)$')
      unless st.success?
        obj_out, = run_cmd!(["git", "-c", "safe.directory=*", "-C", cache_repo, "rev-parse", "--git-path", "objects"],
                            label: "cache objects path")
        obj_dir = obj_out.strip
        obj_dir = File.expand_path(obj_dir, cache_repo) unless obj_dir.start_with?("/")
        alt_file = File.join(up_dir, ".git", "objects", "info", "alternates")
        existing = File.exist?(alt_file) ? File.readlines(alt_file, chomp: true) : []
        File.open(alt_file, "a") { |f| f.puts(obj_dir) } unless existing.include?(obj_dir)

        sh_out, = run_cmd!(["git", "-c", "safe.directory=*", "-C", cache_repo, "rev-parse", "--git-path", "shallow"],
                           label: "cache shallow path")
        sh_src = sh_out.strip
        sh_src = File.expand_path(sh_src, cache_repo) unless sh_src.start_with?("/")
        FileUtils.cp(sh_src, File.join(up_dir, ".git", "shallow")) if File.exist?(sh_src) && File.size?(sh_src)
      end
    end

    _, _, have_commit = Open3.capture3("git", "-C", up_dir, "cat-file", "-e", "#{commit}^{commit}")
    unless have_commit.success?
      run_cmd!(["git", "-C", up_dir, "config", "remote.origin.promisor", "true"], label: "git promisor")
      run_cmd!(["git", "-C", up_dir, "config", "remote.origin.partialclonefilter", "blob:none"], label: "git filter")
      run_cmd!(["git", "-C", up_dir, "fetch", "--depth=1", "--no-tags", "--filter=blob:none", "origin", commit],
               label: "fetch upstream benchmarks")
    end

    run_cmd!(["git", "-C", up_dir, "sparse-checkout", "init", "--no-cone"], label: "sparse init")
    patterns = files.keys.map { |rel| "/#{rel}" }
    run_cmd!(["git", "-C", up_dir, "sparse-checkout", "set", *patterns], label: "sparse set")
    run_cmd!(["git", "-C", up_dir, "checkout", "-q", "--force", "--detach", commit], label: "checkout upstream benchmarks")

    files.each do |rel, expected_sha|
      full = File.join(up_dir, rel)
      raise BenchmarkError, "missing pinned upstream benchmark file: #{rel}" unless File.exist?(full)

      actual = sha256_file(full)
      unless actual == expected_sha
        raise BenchmarkError, "upstream benchmark SHA-256 mismatch for #{rel}: actual=#{actual} expected=#{expected_sha}"
      end
    end

    [up_dir, pins]
  end

  def ensure_port_tarball(repo_root, port_name, ports_cache_dir)
    port_file = File.join(repo_root, "ports", port_name, "PORT")
    meta = parse_port_header_kv(port_file)
    url = meta.fetch("UPSTREAM_URL")
    expected_sha = meta.fetch("UPSTREAM_SHA256").downcase
    filename = File.basename(url.split("?").first)
    FileUtils.mkdir_p(ports_cache_dir)
    tarball = File.join(ports_cache_dir, filename)

    unless File.exist?(tarball) && sha256_file(tarball) == expected_sha
      tmp = "#{tarball}.tmp.#{Process.pid}"
      run_cmd!(["curl", "-fsSL", "--retry", "3", "-o", tmp, url], label: "fetch upstream tarball #{port_name}")
      got = sha256_file(tmp)
      unless got == expected_sha
        File.delete(tmp) if File.exist?(tmp)
        raise BenchmarkError, "tarball SHA-256 mismatch for #{port_name}: actual=#{got} expected=#{expected_sha}"
      end
      File.rename(tmp, tarball)
    end

    [tarball, meta]
  end

  def host_clang_version(host_clang)
    out, = run_cmd!([host_clang, "--version"], label: "host clang --version")
    out.lines.first.to_s.strip
  end

  PYTHON_DISABLED_MODULES = %w[
    _ssl _hashlib _sqlite3 _bz2 _lzma _ctypes zlib
    pyexpat _elementtree
    _dbm _gdbm _curses _curses_panel readline _uuid _tkinter _crypt
  ].freeze

  def bench_interpreter_spec(port_name, side: :clang)
    is_filc = (side.to_sym == :filc)
    case port_name
    when "lua"
      {
        "recipe_tag" => "lua-sym-O2-v2",
        "build_system" => "custom",
        "cflags" => "-O2",
        "configure_args" => [],
        "configure_env" => {},
        "make_args" => "-C src linux-noreadline",
        "filc_only_configure_args" => [],
        "filc_only_env" => {},
        "filc_only_rationale" => "None (unmodified upstream Lua 5.4.7, 0 patches)."
      }
    when "python"
      common_args = %w[--disable-test-modules --without-ensurepip]
      common_env = PYTHON_DISABLED_MODULES.each_with_object({}) { |m, h| h["py_cv_module_#{m}"] = "n/a" }
      filc_args = %w[--without-pymalloc --without-freelists]
      filc_env = {
        "ac_cv_gcc_asm_for_x64" => "no",
        "ac_cv_gcc_asm_for_x87" => "no",
        "ac_cv_gcc_asm_for_mc68881" => "no"
      }
      {
        "recipe_tag" => "python-sym-minimal-O2-v3",
        "build_system" => "autotools",
        "cflags" => "-O2",
        "configure_args" => is_filc ? (common_args + filc_args) : common_args,
        "configure_env" => is_filc ? common_env.merge(filc_env) : common_env,
        "make_args" => "",
        "filc_only_configure_args" => filc_args,
        "filc_only_env" => filc_env,
        "filc_only_rationale" => "Fil-C requires per-object capabilities (--without-pymalloc --without-freelists) and portable C dtoa (no inline x86/x87 asm)."
      }
    when "ruby4.0"
      common_args = %w[
        --enable-shared --enable-load-relative
        --program-suffix=4.0 --with-soname=ruby4.0
        --disable-yjit --disable-zjit --disable-install-doc
        --without-gcc --without-valgrind --without-gmp --without-jemalloc
        --with-thread=pthread --with-coroutine=pthread --with-setjmp-type=_setjmp
        --with-ext=json,json/*,monitor,stringio
      ]
      common_env = { "ac_cv_lib_z_uncompress" => "no" }
      filc_env = { "ac_cv_func___builtin_setjmp" => "no" }
      {
        "recipe_tag" => "ruby40-sym-minimal-O2-v2",
        "build_system" => "autotools",
        "cflags" => "-O2",
        "configure_args" => common_args,
        "configure_env" => is_filc ? common_env.merge(filc_env) : common_env,
        "make_args" => "",
        "filc_only_configure_args" => [],
        "filc_only_env" => filc_env,
        "filc_only_rationale" => "Fil-C applies ports/ruby4.0/patches (modular Fil-C GC backend gc/filc/filc_gc.c, capability-bearing VALUE) and disables __builtin_setjmp."
      }
    when "php8.5"
      common_args = %w[
        --program-suffix=8.5
        --disable-all --disable-cgi --disable-phpdbg
        --disable-fiber-asm --without-pcre-jit
        --disable-opcache-jit --disable-huge-code-pages
      ]
      filc_env = {
        "ac_cv_have_decl_UFFDIO_WRITEPROTECT_MODE_WP" => "no",
        "php_cv_have_fpu_inline_asm_x86" => "no",
        "php_cv_preserve_none" => "no"
      }
      {
        "recipe_tag" => "php85-sym-cli-O2-v2",
        "build_system" => "autotools",
        "cflags" => "-O2",
        "configure_args" => common_args,
        "configure_env" => is_filc ? filc_env : {},
        "make_args" => "",
        "filc_only_configure_args" => [],
        "filc_only_env" => filc_env,
        "filc_only_rationale" => "Fil-C applies ports/php8.5/patches (USE_ZEND_ALLOC=0 tracked system allocator, portable C paths) and disables x86 FPU inline asm and preserve_none tailcall VM (host clang retains its default preserve_none tailcall VM)."
      }
    else
      raise BenchmarkError, "unsupported benchmark interpreter: #{port_name}"
    end
  end

  def clang_ref_build_spec(port_name)
    s = bench_interpreter_spec(port_name, side: :clang)
    {
      "recipe_tag" => s["recipe_tag"],
      "build_system" => s["build_system"],
      "cflags" => s["cflags"],
      "configure_args" => s["configure_args"].join(" "),
      "configure_env" => s["configure_env"],
      "make_args" => s["make_args"]
    }
  end

  def interpreter_build_flags_summary(repo_root)
    INTERPRETER_PORTS.each_with_object({}) do |pname, acc|
      port_file = File.join(repo_root, "ports", pname, "PORT")
      meta = parse_port_header_kv(port_file)
      filc_s = bench_interpreter_spec(pname, side: :filc)
      clang_s = bench_interpreter_spec(pname, side: :clang)
      acc[pname] = {
        "version" => meta["VERSION"],
        "upstream_sha256" => meta["UPSTREAM_SHA256"].to_s.downcase,
        "filc_bench" => {
          "recipe_tag" => filc_s["recipe_tag"],
          "build_system" => filc_s["build_system"],
          "cflags" => filc_s["cflags"],
          "configure_args" => filc_s["configure_args"].join(" "),
          "configure_env" => filc_s["configure_env"],
          "make_args" => filc_s["make_args"],
          "filc_only_configure_args" => filc_s["filc_only_configure_args"],
          "filc_only_env" => filc_s["filc_only_env"],
          "filc_only_rationale" => filc_s["filc_only_rationale"],
          "patches" => port_patch_files(repo_root, pname).map { |f| File.basename(f) }
        },
        "clang_reference" => {
          "recipe_tag" => clang_s["recipe_tag"],
          "build_system" => clang_s["build_system"],
          "cflags" => clang_s["cflags"],
          "configure_args" => clang_s["configure_args"].join(" "),
          "configure_env" => clang_s["configure_env"],
          "make_args" => clang_s["make_args"]
        }
      }
    end
  end

  def clang_ref_cache_key(port_name:, version:, upstream_sha:, host_clang_ver:, container_image:, ref_spec:)
    env_str = (ref_spec["configure_env"] || {}).sort.map { |k, v| "#{k}=#{v}" }.join(";")
    cfg_args = ref_spec["configure_args"].is_a?(Array) ? ref_spec["configure_args"].join(" ") : ref_spec["configure_args"].to_s
    parts = [
      "format=clang-bench-interp-v2",
      "host_clang_ver=#{host_clang_ver}",
      "container_image=#{container_image}",
      "port_name=#{port_name}",
      "version=#{version}",
      "upstream_sha=#{upstream_sha}",
      "recipe_tag=#{ref_spec.fetch('recipe_tag')}",
      "cflags=#{ref_spec['cflags']}",
      "configure_args=#{cfg_args}",
      "configure_env=#{env_str}",
      "make_args=#{ref_spec['make_args']}"
    ]
    sha256_string(parts.join("\n"))[0, 16]
  end

  def filc_bench_interp_cache_key(repo_root, port_name:, version:, upstream_sha:, tc_info:, container_image:, spec:)
    env_str = (spec["configure_env"] || {}).sort.map { |k, v| "#{k}=#{v}" }.join(";")
    cfg_args = spec["configure_args"].is_a?(Array) ? spec["configure_args"].join(" ") : spec["configure_args"].to_s
    parts = [
      "format=filc-bench-interp-v2",
      "toolchain_sha256=#{tc_info.fetch('toolchain_sha256')}",
      "container_image=#{container_image}",
      "port_name=#{port_name}",
      "version=#{version}",
      "upstream_sha=#{upstream_sha}",
      "recipe_tag=#{spec.fetch('recipe_tag')}",
      "cflags=#{spec['cflags']}",
      "configure_args=#{cfg_args}",
      "configure_env=#{env_str}",
      "make_args=#{spec['make_args']}"
    ]
    pdir = File.join(repo_root, "ports", port_name)
    pfile = File.join(pdir, "PORT")
    parts << "PORT=#{sha256_file(pfile)}" if File.file?(pfile)
    patch_dir = File.join(pdir, "patches")
    if Dir.exist?(patch_dir)
      Dir.glob(File.join(patch_dir, "**", "*")).sort.each do |pf|
        next unless File.file?(pf)

        rel = pf.delete_prefix("#{pdir}/")
        parts << "#{rel}=#{sha256_file(pf)}"
      end
    end
    sha256_string(parts.join("\n"))[0, 16]
  end

  def interpreter_bin_rel(port_name)
    case port_name
    when "lua" then "bin/lua"
    when "python" then "bin/python3"
    when "ruby4.0" then "bin/ruby4.0"
    when "php8.5" then "bin/php8.5"
    else raise BenchmarkError, "unknown interpreter: #{port_name}"
    end
  end

  def ensure_bench_interpreter!(repo_root, port_name, side:, ports_cache_dir:, ref_cache_dir:, jobs:,
                                container_image: "unknown", host_clang: nil, host_clangxx: nil,
                                host_clang_ver: nil, tc_info: nil, work_dir: nil)
    is_filc = (side.to_sym == :filc)
    tarball, meta = ensure_port_tarball(repo_root, port_name, ports_cache_dir)
    version = meta.fetch("VERSION")
    extract_dir = meta.fetch("EXTRACT_DIR")
    upstream_sha = meta.fetch("UPSTREAM_SHA256").downcase
    spec = bench_interpreter_spec(port_name, side: side)

    stable_pizfix = nil
    if is_filc
      stable_pizfix = ensure_filc_stable_sysroot!(tc_info, ref_cache_dir: ref_cache_dir, container_image: container_image)
      cache_key = filc_bench_interp_cache_key(
        repo_root,
        port_name: port_name, version: version, upstream_sha: upstream_sha,
        tc_info: tc_info, container_image: container_image, spec: spec
      )
      install_dir = File.join(ref_cache_dir, "filc-bench-#{port_name}-#{version}-#{cache_key}")
      marker = File.join(install_dir, ".bench-filc-ready")
      lock_path = File.join(ref_cache_dir, ".filc-bench-#{port_name}-#{cache_key}.lock")
      tag = "FILC BENCH"
    else
      cache_key = clang_ref_cache_key(
        port_name: port_name, version: version, upstream_sha: upstream_sha,
        host_clang_ver: host_clang_ver, container_image: container_image, ref_spec: spec
      )
      install_dir = File.join(ref_cache_dir, "clang-bench-#{port_name}-#{version}-#{cache_key}")
      marker = File.join(install_dir, ".bench-ref-ready")
      lock_path = File.join(ref_cache_dir, ".clang-bench-#{port_name}-#{cache_key}.lock")
      tag = "CLANG BENCH"
    end

    bin_path = File.join(install_dir, interpreter_bin_rel(port_name))
    lib_dirs = [File.join(install_dir, "lib")]
    lib_dirs << File.join(stable_pizfix, "lib") if stable_pizfix

    FileUtils.mkdir_p(ref_cache_dir)
    File.open(lock_path, File::CREAT | File::RDWR, 0o666) do |lockf|
      lockf.flock(File::LOCK_EX)
      if File.exist?(marker) && File.executable?(bin_path)
        $stdout.puts "#{tag} CACHE HIT: #{port_name} #{version} (#{install_dir})"
        $stdout.flush
        return { "prefix" => install_dir, "bin" => bin_path, "version" => version, "lib_dirs" => lib_dirs }
      end

      $stdout.puts "#{tag} CACHE MISS: building #{port_name} #{version} into #{install_dir}"
      $stdout.flush

      Dir.mktmpdir("bench-#{side}-#{port_name}-") do |tmp|
        run_cmd!(["tar", "-xf", tarball, "-C", tmp], label: "extract #{port_name} for #{side} bench")
        src = File.join(tmp, extract_dir)

        if is_filc
          apply_port_patches!(repo_root, port_name, src)
          if port_name == "ruby4.0"
            %w[parse.c parse.h ext/ripper/ripper.y ext/ripper/ripper.c].each do |gen|
              p = File.join(src, gen)
              File.delete(p) if File.exist?(p)
            end
          end
        end

        FileUtils.rm_rf(install_dir)
        FileUtils.mkdir_p(install_dir)

        if is_filc
          wdir = File.join(work_dir || tmp, "filc-wrappers-#{port_name}-#{Process.pid}")
          prepare_filc_interp_wrappers!(tc_info, stable_pizfix, wdir)
          cc_bin = File.join(wdir, "clang")
          cxx_bin = File.join(wdir, "clang++")
          ar_bin = tc_info.fetch("ar")
          ranlib_bin = tc_info.fetch("ranlib")
          nm_bin = tc_info.fetch("nm")
          rpaths = ["-Wl,-rpath,#{install_dir}/lib", "-Wl,-rpath,#{stable_pizfix}/lib"].join(" ")
          build_env = {
            "CC" => cc_bin,
            "CXX" => cxx_bin,
            "AR" => ar_bin,
            "RANLIB" => ranlib_bin,
            "NM" => nm_bin,
            "CFLAGS" => spec.fetch("cflags"),
            "CXXFLAGS" => spec.fetch("cflags"),
            "LDFLAGS" => rpaths,
            "HOME" => "/tmp",
            "PATH" => "#{wdir}:#{ENV['PATH']}",
            "RUBYOPT" => nil, "RUBYLIB" => nil, "GEM_HOME" => nil, "GEM_PATH" => nil
          }
        else
          cc_bin = host_clang
          cxx_bin = host_clangxx || host_clang.sub(/clang\z/, "clang++")
          ar_bin = "ar"
          ranlib_bin = "ranlib"
          build_env = {
            "CC" => cc_bin,
            "CXX" => cxx_bin,
            "CFLAGS" => spec.fetch("cflags"),
            "CXXFLAGS" => spec.fetch("cflags"),
            "LDFLAGS" => "-Wl,-rpath,#{install_dir}/lib",
            "HOME" => "/tmp",
            "RUBYOPT" => nil, "RUBYLIB" => nil, "GEM_HOME" => nil, "GEM_PATH" => nil
          }
        end

        cfg_env_args = spec.fetch("configure_env").sort.map { |k, v| "#{k}=#{v}" }

        case port_name
        when "lua"
          run_cmd!(
            ["make", "-j#{jobs}", "-C", "src", "linux-noreadline",
             "CC=#{cc_bin} -std=gnu99", "AR=#{ar_bin} rcu", "RANLIB=#{ranlib_bin}", "MYCFLAGS="],
            env: build_env, chdir: src, label: "build #{side} bench lua"
          )
          run_cmd!(["make", "install", "INSTALL_TOP=#{install_dir}"],
                   env: build_env, chdir: src, label: "install #{side} bench lua")
        when "python"
          run_cmd!(
            ["./configure", "--prefix=#{install_dir}", *spec.fetch("configure_args"), *cfg_env_args],
            env: build_env.merge(spec.fetch("configure_env")), chdir: src, label: "configure #{side} bench python"
          )
          run_cmd!(["make", "-j#{jobs}"], env: build_env, chdir: src, label: "build #{side} bench python")
          run_cmd!(["make", "install"], env: build_env, chdir: src, label: "install #{side} bench python")
        when "ruby4.0"
          run_cmd!(
            ["./configure", "--prefix=#{install_dir}", *spec.fetch("configure_args"), *cfg_env_args],
            env: build_env.merge(spec.fetch("configure_env")), chdir: src, label: "configure #{side} bench ruby4.0"
          )
          run_cmd!(["make", "-j#{jobs}"], env: build_env, chdir: src, label: "build #{side} bench ruby4.0")
          run_cmd!(["make", "-j#{jobs}", "install"], env: build_env, chdir: src, label: "install #{side} bench ruby4.0")
        when "php8.5"
          run_cmd!(
            ["./configure", "--prefix=#{install_dir}", *spec.fetch("configure_args"), *cfg_env_args],
            env: build_env.merge(spec.fetch("configure_env")), chdir: src, label: "configure #{side} bench php8.5"
          )
          run_cmd!(["make", "-j#{jobs}"], env: build_env, chdir: src, label: "build #{side} bench php8.5")
          run_cmd!(["make", "install"], env: build_env, chdir: src, label: "install #{side} bench php8.5")
        end

        raise BenchmarkError, "#{side} bench binary missing after build: #{bin_path}" unless File.executable?(bin_path)

        File.write(marker, "side=#{side}\nkey=#{cache_key}\nrecipe=#{spec['recipe_tag']}\n", encoding: "UTF-8")
      end
    end

    { "prefix" => install_dir, "bin" => bin_path, "version" => version, "lib_dirs" => lib_dirs }
  end

  def ensure_clang_interpreter!(repo_root, port_name, host_clang:, host_clang_ver:, ports_cache_dir:, ref_cache_dir:, jobs:,
                                container_image: "unknown", host_clangxx: nil)
    ensure_bench_interpreter!(
      repo_root, port_name,
      side: :clang,
      ports_cache_dir: ports_cache_dir,
      ref_cache_dir: ref_cache_dir,
      jobs: jobs,
      container_image: container_image,
      host_clang: host_clang,
      host_clangxx: host_clangxx,
      host_clang_ver: host_clang_ver
    )
  end

  def ensure_filc_interpreter!(repo_root, port_name, tc_info:, ports_cache_dir:, ref_cache_dir:, jobs:,
                               container_image: "unknown", work_dir: nil)
    ensure_bench_interpreter!(
      repo_root, port_name,
      side: :filc,
      ports_cache_dir: ports_cache_dir,
      ref_cache_dir: ref_cache_dir,
      jobs: jobs,
      container_image: container_image,
      tc_info: tc_info,
      work_dir: work_dir
    )
  end

  def collect_machine_info(cpus:, container_image:, host_clang_ver:)
    uname_s, = run_cmd!(["uname", "-a"], label: "uname -a")
    cpu_model = "unknown"
    if File.exist?("/proc/cpuinfo")
      line = File.foreach("/proc/cpuinfo").find { |l| l.start_with?("model name") }
      cpu_model = line.split(":", 2).last.strip if line
    end
    mem_kib = nil
    if File.exist?("/proc/meminfo")
      line = File.foreach("/proc/meminfo").find { |l| l.start_with?("MemTotal:") }
      mem_kib = line.split[1].to_i if line
    end
    {
      "arch" => RbConfig::CONFIG["host_cpu"],
      "uname" => uname_s.strip,
      "cpu_model" => cpu_model,
      "nproc_total" => Etc.nprocessors,
      "taskset_cpus" => cpus,
      "mem_total_kib" => mem_kib,
      "host_clang_version" => host_clang_ver,
      "container_image" => container_image,
      "is_vm" => true
    }
  end

  def compile_pair!(name:, src:, filc_compiler:, clang_compiler:, flags:, out_dir:)
    filc_bin = File.join(out_dir, "filc_#{name}")
    clang_bin = File.join(out_dir, "clang_#{name}")
    run_cmd!([filc_compiler, *flags, src, "-o", filc_bin], label: "compile filc #{name}")
    run_cmd!([clang_compiler, *flags, src, "-o", clang_bin], label: "compile clang #{name}")
    [filc_bin, clang_bin]
  end

  def c_workload_definitions(repo_root, up_dir)
    [
      # Group 1: alloc
      { name: "alloc_small_churn", group: "alloc", lang: :c,
        src: File.join(repo_root, "benchmarks", "src", "alloc_small_churn.c"),
        source: "benchmarks/src/alloc_small_churn.c", flags: %w[-O3 -Wall -Wextra -Werror],
        args: [], smoke_args: %w[10000], mode: :exact },
      { name: "alloc_mixed_sizes", group: "alloc", lang: :c,
        src: File.join(repo_root, "benchmarks", "src", "alloc_mixed_sizes.c"),
        source: "benchmarks/src/alloc_mixed_sizes.c", flags: %w[-O3 -Wall -Wextra -Werror],
        args: [], smoke_args: %w[5000], mode: :exact },
      # Group 2: gc
      { name: "gc_throughput", group: "gc", lang: :c,
        src: File.join(repo_root, "benchmarks", "src", "gc_throughput.c"),
        source: "benchmarks/src/gc_throughput.c", flags: %w[-O3 -Wall -Wextra -Werror],
        args: [], smoke_args: %w[4], mode: :exact },
      { name: "gc_pause_latency", group: "gc", lang: :c,
        src: File.join(repo_root, "benchmarks", "src", "gc_pause_latency.c"),
        source: "benchmarks/src/gc_pause_latency.c", flags: %w[-O3 -Wall -Wextra -Werror],
        args: [], smoke_args: %w[500], mode: :gc_pause, parse_gc_pause: true },
      # Group 3: pointer
      { name: "binarytrees", group: "pointer", lang: :cxx,
        src: File.join(up_dir, "filc", "benchmarks", "binarytrees.cpp"),
        source: "upstream:filc/benchmarks/binarytrees.cpp",
        flags: %w[-O3 -std=c++20 -D_LIBCPP_KEEP_TRANSITIVE_INCLUDES_LLVM23],
        args: %w[19], smoke_args: %w[8], mode: :exact,
        exclude_rss_from_mean: true,
        rss_exclusion_reason: "upstream binarytrees.cpp relies on GC and never calls delete, causing ~4 GiB unbounded heap leak on plain clang" },
      { name: "richards", group: "pointer", lang: :c,
        src: File.join(up_dir, "filc", "benchmarks", "richards.c"),
        source: "upstream:filc/benchmarks/richards.c",
        flags: ["-O3", "-Dbench100", "-idirafter", File.join(repo_root, "benchmarks", "runner", "compat")],
        args: [], smoke_args: [], mode: :exact, output_stream: :stderr },
      { name: "deltablue", group: "pointer", lang: :c,
        src: File.join(up_dir, "filc", "benchmarks", "deltablue.c"),
        source: "upstream:filc/benchmarks/deltablue.c", flags: %w[-O3 -std=gnu17],
        args: [], smoke_args: [], mode: :deltablue },
      # Group 4: compute
      { name: "nbody", group: "compute", lang: :c,
        src: File.join(up_dir, "filc", "benchmarks", "n-body-2.c"),
        source: "upstream:filc/benchmarks/n-body-2.c", flags: %w[-O3 -lm],
        args: %w[10000000], smoke_args: %w[10000], mode: :exact },
      { name: "nbody_simd", group: "compute", lang: :c,
        src: File.join(up_dir, "filc", "benchmarks", "n-body.c"),
        source: "upstream:filc/benchmarks/n-body.c", flags: %w[-O3 -march=ivybridge -lm],
        args: %w[10000000], smoke_args: %w[10000], mode: :nbody_simd },
      { name: "spectralnorm", group: "compute", lang: :c,
        src: File.join(up_dir, "filc", "benchmarks", "spectralnorm.c"),
        source: "upstream:filc/benchmarks/spectralnorm.c", flags: %w[-O3 -mavx -lm],
        args: %w[3000], smoke_args: %w[100], mode: :exact },
      { name: "fannkuch_redux", group: "compute", lang: :cxx,
        src: File.join(up_dir, "filc", "benchmarks", "fannkuch-redux-2.cpp"),
        source: "upstream:filc/benchmarks/fannkuch-redux-2.cpp",
        flags: %w[-O3 -std=c++20 -D_LIBCPP_KEEP_TRANSITIVE_INCLUDES_LLVM23],
        args: %w[11], smoke_args: %w[7], mode: :exact },
      # Group 5: strings
      { name: "string_parse_tokenize", group: "strings", lang: :c,
        src: File.join(repo_root, "benchmarks", "src", "string_parse_tokenize.c"),
        source: "benchmarks/src/string_parse_tokenize.c", flags: %w[-O3 -Wall -Wextra -Werror],
        args: [], smoke_args: %w[1], mode: :exact },
      { name: "json_lexer_utf8", group: "strings", lang: :c,
        src: File.join(repo_root, "benchmarks", "src", "json_lexer_utf8.c"),
        source: "benchmarks/src/json_lexer_utf8.c", flags: %w[-O3 -Wall -Wextra -Werror],
        args: [], smoke_args: %w[1], mode: :exact }
    ]
  end

  def interpreter_workload_definitions(repo_root, up_dir)
    wdir = File.join(repo_root, "benchmarks", "workloads")
    bdata = File.join(up_dir, "benchmarkData")
    [
      # Lua 5.4.7
      { name: "lua_richards", port: "lua", filc_bin: "lua",
        script: File.join(wdir, "richards_lua.lua"),
        extra_files: [File.join(bdata, "richards.lua")],
        args: [File.join(wdir, "richards_lua.lua"), File.join(bdata, "richards.lua")],
        smoke_args: [File.join(wdir, "richards_lua.lua"), File.join(bdata, "richards.lua")],
        source: "upstream:benchmarkData/richards.lua" },
      { name: "lua_binarytrees", port: "lua", filc_bin: "lua",
        script: File.join(wdir, "binarytrees.lua"),
        args: [File.join(wdir, "binarytrees.lua")],
        smoke_args: [File.join(wdir, "binarytrees.lua"), "6"],
        source: "benchmarks/workloads/binarytrees.lua" },
      { name: "lua_fannkuch", port: "lua", filc_bin: "lua",
        script: File.join(wdir, "fannkuch.lua"),
        args: [File.join(wdir, "fannkuch.lua")],
        smoke_args: [File.join(wdir, "fannkuch.lua"), "6"],
        source: "benchmarks/workloads/fannkuch.lua" },
      # Python 3.12.16
      { name: "python_richards", port: "python", filc_bin: "python3",
        script: File.join(wdir, "richards_py_10x.py"),
        extra_files: [File.join(bdata, "richards.py")],
        args: [File.join(wdir, "richards_py_10x.py"), bdata],
        smoke_args: [File.join(wdir, "richards_py_10x.py"), bdata, "1"],
        source: "upstream:benchmarkData/richards.py" },
      { name: "python_nbody", port: "python", filc_bin: "python3",
        script: File.join(bdata, "nbody.py"),
        args: [File.join(bdata, "nbody.py"), "50000"],
        smoke_args: [File.join(bdata, "nbody.py"), "1000"],
        source: "upstream:benchmarkData/nbody.py" },
      { name: "python_binarytrees", port: "python", filc_bin: "python3",
        script: File.join(wdir, "binarytrees.py"),
        args: [File.join(wdir, "binarytrees.py")],
        smoke_args: [File.join(wdir, "binarytrees.py"), "6"],
        source: "benchmarks/workloads/binarytrees.py" },
      { name: "python_fannkuch", port: "python", filc_bin: "python3",
        script: File.join(wdir, "fannkuch.py"),
        args: [File.join(wdir, "fannkuch.py")],
        smoke_args: [File.join(wdir, "fannkuch.py"), "6"],
        source: "benchmarks/workloads/fannkuch.py" },
      # Ruby 4.0.10 (only 4.0, no 3.3)
      { name: "ruby_binarytrees", port: "ruby4.0", filc_bin: "ruby4.0",
        script: File.join(wdir, "binarytrees.rb"),
        args: [File.join(wdir, "binarytrees.rb")],
        smoke_args: [File.join(wdir, "binarytrees.rb"), "6"],
        source: "benchmarks/workloads/binarytrees.rb" },
      { name: "ruby_fannkuch", port: "ruby4.0", filc_bin: "ruby4.0",
        script: File.join(wdir, "fannkuch.rb"),
        args: [File.join(wdir, "fannkuch.rb")],
        smoke_args: [File.join(wdir, "fannkuch.rb"), "6"],
        source: "benchmarks/workloads/fannkuch.rb" },
      { name: "ruby_json_loop", port: "ruby4.0", filc_bin: "ruby4.0",
        script: File.join(wdir, "json_loop.rb"),
        args: [File.join(wdir, "json_loop.rb")],
        smoke_args: [File.join(wdir, "json_loop.rb"), "10"],
        source: "benchmarks/workloads/json_loop.rb" },
      # PHP 8.5.13
      { name: "php_binarytrees", port: "php8.5", filc_bin: "php8.5",
        script: File.join(wdir, "binarytrees.php"),
        args: [File.join(wdir, "binarytrees.php")],
        smoke_args: [File.join(wdir, "binarytrees.php"), "6"],
        source: "benchmarks/workloads/binarytrees.php" },
      { name: "php_fannkuch", port: "php8.5", filc_bin: "php8.5",
        script: File.join(wdir, "fannkuch.php"),
        args: [File.join(wdir, "fannkuch.php")],
        smoke_args: [File.join(wdir, "fannkuch.php"), "6"],
        source: "benchmarks/workloads/fannkuch.php" },
      { name: "php_json_loop", port: "php8.5", filc_bin: "php8.5",
        script: File.join(wdir, "json_loop.php"),
        args: [File.join(wdir, "json_loop.php")],
        smoke_args: [File.join(wdir, "json_loop.php"), "10"],
        source: "benchmarks/workloads/json_loop.php" }
    ]
  end

  # Compile all selected C/C++ workloads with BOTH Fil-C and host clang, run a
  # fast minimal-input smoke test on every compiled Fil-C binary, and validate
  # all interpreter workload scripts BEFORE spending ~35-40 min building ports.
  def run_compile_preflight!(repo_root:, tc_info:, up_dir:, work_dir:, host_clang:, host_clangxx:, selected_groups:,
                             c_defs: nil, interp_defs: nil, panic_dir: nil, version: nil)
    bin_dir = File.join(work_dir, "compiled")
    FileUtils.mkdir_p(bin_dir)

    pizfix = tc_info.fetch("pizfix")
    filc_cc = tc_info.fetch("clang")
    filc_cxx = tc_info.fetch("clangxx")

    filc_env = {
      "LD_LIBRARY_PATH" => [File.join(pizfix, "lib"), ENV["LD_LIBRARY_PATH"]].compact.reject(&:empty?).join(":"),
      "RUBYLIB" => nil,
      "RUBYOPT" => nil,
      "GEM_HOME" => nil,
      "GEM_PATH" => nil
    }
    clang_base_env = {
      "RUBYLIB" => nil,
      "RUBYOPT" => nil,
      "GEM_HOME" => nil,
      "GEM_PATH" => nil
    }

    compiled_specs = []
    (c_defs || c_workload_definitions(repo_root, up_dir)).each do |d|
      next unless selected_groups.include?(d[:group])

      raise BenchmarkError, "preflight: source missing for #{d[:name]}: #{d[:src]}" unless File.file?(d[:src])

      fcc = d[:lang] == :cxx ? filc_cxx : filc_cc
      ccc = d[:lang] == :cxx ? host_clangxx : host_clang
      filc_bin, clang_bin = compile_pair!(
        name: d[:name], src: d[:src], filc_compiler: fcc, clang_compiler: ccc,
        flags: d[:flags], out_dir: bin_dir
      )

      smoke_args = d.key?(:smoke_args) ? d[:smoke_args] : d[:args]
      out_stream = (d[:output_stream] || :stdout).to_sym
      norm_mode = (d[:mode] || :exact).to_sym

      f_out, f_err, f_st = Open3.capture3(filc_env, filc_bin, *smoke_args)
      check_for_filc_panic!(f_err, "#{d[:name]} [filc preflight smoke]", panic_dir: panic_dir, version: version)
      unless f_st.success?
        raise BenchmarkError,
              "preflight smoke failed for #{d[:name]} [filc] (rc=#{f_st.exitstatus}, args=#{smoke_args.join(' ')}):\n#{f_err.to_s.lines.first(40).join}"
      end

      c_out, c_err, c_st = Open3.capture3(clang_base_env, clang_bin, *smoke_args)
      unless c_st.success?
        raise BenchmarkError,
              "preflight smoke failed for #{d[:name]} [clang] (rc=#{c_st.exitstatus}, args=#{smoke_args.join(' ')}):\n#{c_err.to_s.lines.first(40).join}"
      end

      f_norm = normalize_stdout(extract_output_stream(f_out, f_err, out_stream), mode: norm_mode)
      c_norm = normalize_stdout(extract_output_stream(c_out, c_err, out_stream), mode: norm_mode)
      if f_norm.strip.empty? || c_norm.strip.empty?
        raise BenchmarkError,
              "preflight smoke empty #{out_stream} output for #{d[:name]} (filc=#{f_norm.bytesize}B, clang=#{c_norm.bytesize}B)"
      end
      if f_norm != c_norm
        raise BenchmarkError,
              "preflight smoke #{out_stream} mismatch for #{d[:name]}:\n--- filc ---\n#{f_norm}\n--- clang ---\n#{c_norm}"
      end

      compiled_specs << {
        "name" => d[:name],
        "group" => d[:group],
        "source" => d[:source],
        "compiler_flags" => d[:flags].map { |f| f.start_with?("#{repo_root}/") ? f.delete_prefix("#{repo_root}/") : f }.join(" "),
        "filc_cmd" => [filc_bin, *d[:args]],
        "clang_cmd" => [clang_bin, *d[:args]],
        "filc_env" => filc_env,
        "clang_env" => clang_base_env,
        "stdout_mode" => d[:mode],
        "output_stream" => out_stream,
        "parse_gc_pause" => d[:parse_gc_pause] == true,
        "exclude_rss_from_mean" => d[:exclude_rss_from_mean] == true,
        "rss_exclusion_reason" => d[:rss_exclusion_reason]
      }
    end

    checked_scripts = 0
    if selected_groups.include?("interpreters")
      (interp_defs || interpreter_workload_definitions(repo_root, up_dir)).each do |d|
        script = d[:script]
        raise BenchmarkError, "preflight: interpreter workload missing: #{script}" unless File.file?(script) && File.size?(script)

        Array(d[:extra_files]).each do |extra|
          raise BenchmarkError, "preflight: interpreter dependency missing: #{extra}" unless File.file?(extra) && File.size?(extra)
        end

        if script.end_with?(".rb")
          run_cmd!(["ruby", "-c", script], label: "preflight ruby -c #{d[:name]}")
        elsif script.end_with?(".py")
          run_cmd!(
            ["python3", "-B", "-c",
             "import ast, sys; ast.parse(open(sys.argv[1], encoding='utf-8').read(), filename=sys.argv[1])",
             script],
            label: "preflight python ast.parse #{d[:name]}"
          )
        end
        checked_scripts += 1
      end
    end

    $stdout.puts "PREFLIGHT PASS: compiled #{compiled_specs.length} C/C++ workload pairs (Fil-C + host clang), smoke-tested #{compiled_specs.length} Fil-C binaries, verified #{checked_scripts} interpreter scripts"
    $stdout.flush
    compiled_specs
  end

  def build_interpreter_specs(repo_root:, tc_info:, up_dir:, host_clang:, host_clang_ver:,
                              ports_cache_dir:, ref_cache_dir:, jobs:, container_image: "unknown",
                              host_clangxx: nil, work_dir: nil)
    base_clean_env = {
      "RUBYLIB" => nil,
      "RUBYOPT" => nil,
      "GEM_HOME" => nil,
      "GEM_PATH" => nil
    }

    filcs = {}
    refs = {}
    INTERPRETER_PORTS.each do |pname|
      filcs[pname] = ensure_filc_interpreter!(
        repo_root, pname,
        tc_info: tc_info,
        ports_cache_dir: ports_cache_dir,
        ref_cache_dir: ref_cache_dir,
        jobs: jobs,
        container_image: container_image,
        work_dir: work_dir
      )
      refs[pname] = ensure_clang_interpreter!(
        repo_root, pname,
        host_clang: host_clang,
        host_clangxx: host_clangxx,
        host_clang_ver: host_clang_ver,
        ports_cache_dir: ports_cache_dir,
        ref_cache_dir: ref_cache_dir,
        jobs: jobs,
        container_image: container_image
      )
    end

    env_for = lambda do |info|
      ld_parts = Array(info["lib_dirs"]) + [ENV["LD_LIBRARY_PATH"]]
      base_clean_env.merge(
        "LD_LIBRARY_PATH" => ld_parts.compact.reject(&:empty?).uniq.join(":")
      )
    end

    interp_summary = interpreter_build_flags_summary(repo_root)
    interpreter_workload_definitions(repo_root, up_dir).map do |d|
      finfo = filcs.fetch(d[:port])
      cinfo = refs.fetch(d[:port])
      fbin = finfo.fetch("bin")
      raise BenchmarkError, "Fil-C interpreter missing: #{fbin}" unless File.executable?(fbin)

      smoke_args = d.key?(:smoke_args) ? d[:smoke_args] : d[:args]
      {
        "name" => d[:name],
        "group" => "interpreters",
        "source" => d[:source],
        "compiler_flags" => "bench-interp:#{d[:port]}",
        "build_flags" => interp_summary.fetch(d[:port]),
        "filc_cmd" => [fbin, *d[:args]],
        "clang_cmd" => [cinfo.fetch("bin"), *d[:args]],
        "filc_smoke_cmd" => [fbin, *smoke_args],
        "clang_smoke_cmd" => [cinfo.fetch("bin"), *smoke_args],
        "filc_env" => env_for.call(finfo),
        "clang_env" => env_for.call(cinfo),
        "prewarm_roots" => [finfo.fetch("prefix"), cinfo.fetch("prefix")],
        "stdout_mode" => :exact,
        "output_stream" => :stdout,
        "parse_gc_pause" => false
      }
    end
  end

  # Run every interpreter workload once with minimal smoke_args on BOTH Fil-C
  # and host clang right after building interpreters, before timed runs start.
  def run_interpreter_smoke!(specs:, panic_dir: nil, version: nil)
    specs.each do |spec|
      name = spec.fetch("name")
      norm_mode = (spec["stdout_mode"] || :exact).to_sym
      out_stream = (spec["output_stream"] || :stdout).to_sym
      f_cmd = spec["filc_smoke_cmd"] || spec.fetch("filc_cmd")
      c_cmd = spec["clang_smoke_cmd"] || spec.fetch("clang_cmd")

      f_out, f_err, f_st = Open3.capture3(spec.fetch("filc_env", {}), *f_cmd)
      check_for_filc_panic!(f_err, "#{name} [filc interpreter smoke]", panic_dir: panic_dir, version: version)
      unless f_st.success?
        raise BenchmarkError,
              "interpreter smoke failed for #{name} [filc] (rc=#{f_st.exitstatus}):\n#{f_err.to_s.lines.first(40).join}"
      end

      c_out, c_err, c_st = Open3.capture3(spec.fetch("clang_env", {}), *c_cmd)
      unless c_st.success?
        raise BenchmarkError,
              "interpreter smoke failed for #{name} [clang] (rc=#{c_st.exitstatus}):\n#{c_err.to_s.lines.first(40).join}"
      end

      f_norm = normalize_stdout(extract_output_stream(f_out, f_err, out_stream), mode: norm_mode)
      c_norm = normalize_stdout(extract_output_stream(c_out, c_err, out_stream), mode: norm_mode)
      if f_norm.strip.empty? || c_norm.strip.empty?
        raise BenchmarkError,
              "interpreter smoke empty #{out_stream} output for #{name} (filc=#{f_norm.bytesize}B, clang=#{c_norm.bytesize}B)"
      end
      if f_norm != c_norm
        raise BenchmarkError,
              "interpreter smoke #{out_stream} mismatch for #{name}:\n--- filc ---\n#{f_norm}\n--- clang ---\n#{c_norm}"
      end
    end

    $stdout.puts "INTERPRETER SMOKE PASS: verified #{specs.length} interpreter workloads (Fil-C + host clang output parity)"
    $stdout.flush
    specs
  end

  def parse_smaps_summary(raw_smaps)
    groups = Hash.new do |h, k|
      h[k] = {
        "name" => k, "vmas" => 0, "size_kib" => 0, "rss_kib" => 0,
        "pss_kib" => 0, "anonymous_kib" => 0, "private_dirty_kib" => 0,
        "private_clean_kib" => 0, "shared_clean_kib" => 0
      }
    end
    cur = nil
    raw_smaps.to_s.each_line do |raw_line|
      line = raw_line.chomp
      if (m = line.match(/\A[0-9a-f]+-[0-9a-f]+\s+\S+\s+[0-9a-f]+\s+\S+\s+\d+(?:\s+(.*))?\z/))
        label = m[1].to_s.strip
        label = "[anon]" if label.empty?
        label = File.basename(label) if label.start_with?("/")
        cur = groups[label]
        cur["vmas"] += 1
      elsif cur && (km = line.match(/\A(Size|Rss|Pss|Anonymous|Private_Dirty|Private_Clean|Shared_Clean):\s+(\d+)\s+kB/))
        key = "#{km[1].downcase}_kib"
        cur[key] += km[2].to_i
      end
    end
    groups.values.sort_by { |g| [-g["rss_kib"], g["name"]] }
  end

  def parse_smaps_rollup_kv(raw_rollup)
    out = {}
    raw_rollup.to_s.each_line do |line|
      if (m = line.match(/\A([A-Za-z_]+):\s+(\d+)\s+kB/))
        out[m[1]] = m[2].to_i
      end
    end
    out
  end

  def parse_smaps_anon_vmas(raw_smaps)
    vmas = []
    cur = nil
    raw_smaps.to_s.each_line do |raw_line|
      line = raw_line.chomp
      if (m = line.match(/\A([0-9a-f]+-[0-9a-f]+)\s+(\S+)\s+[0-9a-f]+\s+\S+\s+\d+(?:\s+(.*))?\z/))
        label = m[3].to_s.strip
        if label.empty? || label == "[anon]"
          cur = {
            "range" => m[1], "perms" => m[2],
            "size_kib" => 0, "rss_kib" => 0, "pss_kib" => 0,
            "private_dirty_kib" => 0, "anon_huge_kib" => 0, "vm_flags" => ""
          }
          vmas << cur
        else
          cur = nil
        end
      elsif cur
        if (km = line.match(/\A(Size|Rss|Pss|Private_Dirty|AnonHugePages):\s+(\d+)\s+kB/))
          key = case km[1]
                when "AnonHugePages" then "anon_huge_kib"
                else "#{km[1].downcase}_kib"
                end
          cur[key] = km[2].to_i
        elsif (fm = line.match(/\AVmFlags:\s*(.*)\z/))
          cur["vm_flags"] = fm[1].strip
        end
      end
    end
    vmas
  end

  def find_executable_in_path(name)
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
      next if dir.empty?

      cand = File.join(dir, name)
      return cand if File.file?(cand) && File.executable?(cand)
    end
    nil
  end

  def probe_pagemap_scan(host_clang, work_dir)
    src = File.join(work_dir, "probe_pagemap_scan.c")
    bin = File.join(work_dir, "probe_pagemap_scan")
    File.write(src, <<~'C', encoding: "UTF-8")
      #define _GNU_SOURCE
      #include <errno.h>
      #include <fcntl.h>
      #include <stdint.h>
      #include <stdio.h>
      #include <string.h>
      #include <sys/ioctl.h>
      #include <sys/mman.h>
      #include <time.h>
      #include <unistd.h>
      #ifdef __linux__
      #include <linux/fs.h>
      #endif

      #ifndef PAGE_IS_WPALLOWED
      #define PAGE_IS_WPALLOWED (1ULL << 0)
      #endif
      #ifndef PAGE_IS_WRITTEN
      #define PAGE_IS_WRITTEN (1ULL << 1)
      #endif
      #ifndef PAGE_IS_FILE
      #define PAGE_IS_FILE (1ULL << 2)
      #endif
      #ifndef PAGE_IS_PRESENT
      #define PAGE_IS_PRESENT (1ULL << 3)
      #endif
      #ifndef PAGE_IS_SWAPPED
      #define PAGE_IS_SWAPPED (1ULL << 4)
      #endif
      #ifndef PAGE_IS_PFNZERO
      #define PAGE_IS_PFNZERO (1ULL << 5)
      #endif
      #ifndef PAGE_IS_HUGE
      #define PAGE_IS_HUGE (1ULL << 6)
      #endif
      #ifndef PAGEMAP_SCAN
      struct page_region {
          uint64_t start;
          uint64_t end;
          uint64_t categories;
      };
      struct pm_scan_arg {
          uint64_t size;
          uint64_t flags;
          uint64_t start;
          uint64_t end;
          uint64_t walk_end;
          uint64_t vec;
          uint64_t vec_len;
          uint64_t max_pages;
          uint64_t category_inverted;
          uint64_t category_mask;
          uint64_t category_anyof_mask;
          uint64_t return_mask;
      };
      #define PAGEMAP_SCAN _IOWR('f', 16, struct pm_scan_arg)
      #endif

      static double now_us(void) {
          struct timespec ts;
          clock_gettime(CLOCK_MONOTONIC, &ts);
          return ts.tv_sec * 1e6 + ts.tv_nsec / 1e3;
      }

      int main(void) {
          size_t ps = (size_t)sysconf(_SC_PAGESIZE);
          size_t len = 4096ULL * ps;
          unsigned char *buf = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
          if (buf == MAP_FAILED) { perror("mmap"); return 1; }
          /* Touch 2 scattered pages and read 1 untouched page (maps shared zero page). */
          buf[0] = 0x42;
          buf[2048 * ps] = 0x99;
          volatile unsigned char z = buf[1024 * ps];
          (void)z;

          int fd = open("/proc/self/pagemap", O_RDONLY | O_CLOEXEC);
          if (fd < 0) {
              printf("PAGEMAP_SCAN: OPEN_FAILED errno=%d (%s)\n", errno, strerror(errno));
              return 0;
          }
          struct page_region regions[64];
          struct pm_scan_arg arg;
          memset(&arg, 0, sizeof(arg));
          arg.size = sizeof(arg);
          arg.start = (uint64_t)(uintptr_t)buf;
          arg.end = (uint64_t)(uintptr_t)(buf + len);
          arg.vec = (uint64_t)(uintptr_t)regions;
          arg.vec_len = 64;
          arg.category_inverted = PAGE_IS_PFNZERO;
          arg.category_mask = PAGE_IS_PFNZERO;
          arg.category_anyof_mask = PAGE_IS_PRESENT | PAGE_IS_SWAPPED;
          arg.return_mask = PAGE_IS_PRESENT | PAGE_IS_SWAPPED | PAGE_IS_PFNZERO | PAGE_IS_HUGE;

          double t0 = now_us();
          long n = ioctl(fd, PAGEMAP_SCAN, &arg);
          double dt = now_us() - t0;
          if (n < 0) {
              printf("PAGEMAP_SCAN: IOCTL_FAILED errno=%d (%s)\n", errno, strerror(errno));
              close(fd);
              munmap(buf, len);
              return 0;
          }
          size_t reported_pages = 0;
          for (long i = 0; i < n; i++)
              reported_pages += (regions[i].end - regions[i].start) / ps;
          printf("PAGEMAP_SCAN: OK regions=%ld reported_pages=%zu/%zu (expected 2) elapsed=%.1f us\n",
                 n, reported_pages, len / ps, dt);
          for (long i = 0; i < n && i < 8; i++) {
              printf("  region[%ld]: offset_pages=%llu..%llu cats=0x%llx\n",
                     i,
                     (unsigned long long)((regions[i].start - (uint64_t)(uintptr_t)buf) / ps),
                     (unsigned long long)((regions[i].end - (uint64_t)(uintptr_t)buf) / ps),
                     (unsigned long long)regions[i].categories);
          }

          /* Probe MADV_PAGEOUT if supported */
      #ifdef MADV_PAGEOUT
          int mrc = madvise(buf + 2048 * ps, ps, MADV_PAGEOUT);
          int merr = errno;
          memset(&arg, 0, sizeof(arg));
          arg.size = sizeof(arg);
          arg.start = (uint64_t)(uintptr_t)buf;
          arg.end = (uint64_t)(uintptr_t)(buf + len);
          arg.vec = (uint64_t)(uintptr_t)regions;
          arg.vec_len = 64;
          arg.category_inverted = PAGE_IS_PFNZERO;
          arg.category_mask = PAGE_IS_PFNZERO;
          arg.category_anyof_mask = PAGE_IS_PRESENT | PAGE_IS_SWAPPED;
          arg.return_mask = PAGE_IS_PRESENT | PAGE_IS_SWAPPED | PAGE_IS_PFNZERO | PAGE_IS_HUGE;
          long n2 = ioctl(fd, PAGEMAP_SCAN, &arg);
          printf("MADV_PAGEOUT: rc=%d errno=%d regions_after=%ld", mrc, mrc == 0 ? 0 : merr, n2);
          for (long i = 0; i < n2 && i < 8; i++) {
              printf(" [%llu..%llu:0x%llx]",
                     (unsigned long long)((regions[i].start - (uint64_t)(uintptr_t)buf) / ps),
                     (unsigned long long)((regions[i].end - (uint64_t)(uintptr_t)buf) / ps),
                     (unsigned long long)regions[i].categories);
          }
          printf("\n");
      #else
          printf("MADV_PAGEOUT: NOT_DEFINED\n");
      #endif
          close(fd);
          munmap(buf, len);
          return 0;
      }
    C
    out_c, err_c, st_c = Open3.capture3(host_clang, "-O2", src, "-o", bin)
    unless st_c.success?
      return "PAGEMAP_SCAN: COMPILE_FAILED: #{err_c.lines.first(5).join.strip} #{out_c.strip}"
    end
    out, err, st = Open3.capture3(bin)
    st.success? ? out.strip : "PAGEMAP_SCAN: RUN_FAILED rc=#{st.exitstatus}: #{err.strip}"
  end

  def run_interpreter_rss_diagnostics!(repo_root:, tc_info:, host_clang:, host_clang_ver:,
                                       ports_cache_dir:, ref_cache_dir:, jobs:, container_image:,
                                       measure_bin:, cpus:, use_taskset:, work_dir:, version:,
                                       host_clangxx: nil, prewarm_pagecache: false)
    base_clean_env = { "RUBYLIB" => nil, "RUBYOPT" => nil, "GEM_HOME" => nil, "GEM_PATH" => nil }

    filcs = {}
    refs = {}
    INTERPRETER_PORTS.each do |pname|
      filcs[pname] = ensure_filc_interpreter!(
        repo_root, pname,
        tc_info: tc_info, ports_cache_dir: ports_cache_dir, ref_cache_dir: ref_cache_dir,
        jobs: jobs, container_image: container_image, work_dir: work_dir
      )
      refs[pname] = ensure_clang_interpreter!(
        repo_root, pname,
        host_clang: host_clang, host_clangxx: host_clangxx, host_clang_ver: host_clang_ver,
        ports_cache_dir: ports_cache_dir, ref_cache_dir: ref_cache_dir,
        jobs: jobs, container_image: container_image
      )
    end
    filc_env_for = lambda do |pname|
      ld_parts = Array(filcs[pname]["lib_dirs"]) + [ENV["LD_LIBRARY_PATH"]]
      base_clean_env.merge("LD_LIBRARY_PATH" => ld_parts.compact.reject(&:empty?).uniq.join(":"))
    end
    ref_env_for = lambda do |pname|
      ld_parts = Array(refs[pname]["lib_dirs"]) + [ENV["LD_LIBRARY_PATH"]]
      base_clean_env.merge("LD_LIBRARY_PATH" => ld_parts.compact.reject(&:empty?).uniq.join(":"))
    end
    filc_bin_for = ->(pname) { filcs[pname]["bin"] }

    $stdout.puts "=== INTERPRETER RSS DIAGNOSTICS (#{version}) ==="
    if prewarm_pagecache
      diag_roots = [measure_bin] + filcs.values.map { |i| i["prefix"] } + refs.values.map { |i| i["prefix"] }
      pw_targets = collect_prewarm_targets(tc_info: tc_info, extra_roots: diag_roots)
      pw_info = prewarm_pagecache!(pw_targets)
      $stdout.puts format(
        "PAGE_CACHE_PREWARM: read %d ELF/shared-library files (%.1f MiB) in %.3fs",
        pw_info["files_read"], pw_info["bytes_read"] / (1024.0 * 1024.0), pw_info["duration_s"]
      )
      $stdout.flush
    end
    $stdout.puts "\n--- [1/6] Binary sizes & shared library counts ---"
    INTERPRETER_PORTS.each do |pname|
      fbin = filc_bin_for.call(pname)
      cbin = refs[pname]["bin"]
      fsize = File.exist?(fbin) ? (File.size(fbin) / 1024.0).round(1) : 0
      csize = File.exist?(cbin) ? (File.size(cbin) / 1024.0).round(1) : 0
      flibs = begin
        o, _, st = Open3.capture3(filc_env_for.call(pname), "ldd", fbin)
        st.success? ? o.lines.count { |l| l.include?("=>") || l.include?(".so") } : -1
      rescue StandardError
        -1
      end
      clibs = begin
        o, _, st = Open3.capture3(ref_env_for.call(pname), "ldd", cbin)
        st.success? ? o.lines.count { |l| l.include?("=>") || l.include?(".so") } : -1
      rescue StandardError
        -1
      end
      $stdout.puts format("BIN %-10s filc=%8.1f KiB (ldd=%2d) | clang=%8.1f KiB (ldd=%2d)", pname, fsize, flibs, csize, clibs)
    end

    $stdout.puts "\n--- [2/6] Empty-script Peak-RSS (measure_exec, median of 3 runs) ---"
    empty_cases = [
      { label: "lua_empty", port: "lua", args: ["-e", ""], env: {} },
      { label: "python_empty", port: "python", args: ["-c", ""], env: {} },
      { label: "python_no_site", port: "python", args: ["-S", "-c", ""], env: {} },
      { label: "ruby_empty", port: "ruby4.0", args: ["-e", ""], env: {} },
      { label: "ruby_disable_gems", port: "ruby4.0", args: ["--disable-gems", "-e", ""], env: {} },
      { label: "php_empty", port: "php8.5", args: ["-r", ""], env: {} },
      { label: "php_no_ini", port: "php8.5", args: ["-n", "-r", ""], env: {} },
      { label: "php_untracked", port: "php8.5", args: ["-r", ""], env: { "USE_TRACKED_ALLOC" => "0" } },
      { label: "php_zend_alloc", port: "php8.5", args: ["-r", ""], env: { "USE_ZEND_ALLOC" => "1" } }
    ]

    Dir.mktmpdir("bench-rss-diag-", work_dir) do |m_tmp|
      empty_cases.each do |c|
        f_samples = []
        c_samples = []
        3.times do
          fm = measure_once(
            measure_bin: measure_bin,
            cmd: [filc_bin_for.call(c[:port]), *c[:args]],
            env: filc_env_for.call(c[:port]).merge(c[:env]),
            cpus: cpus, use_taskset: use_taskset, tmp_dir: m_tmp
          )
          cm = measure_once(
            measure_bin: measure_bin,
            cmd: [refs[c[:port]]["bin"], *c[:args]],
            env: ref_env_for.call(c[:port]).merge(c[:env]),
            cpus: cpus, use_taskset: use_taskset, tmp_dir: m_tmp
          )
          raise BenchmarkError, "diag #{c[:label]} filc rc=#{fm['exit_code']}: #{fm['stderr']}" unless fm["exit_code"] == 0
          raise BenchmarkError, "diag #{c[:label]} clang rc=#{cm['exit_code']}: #{cm['stderr']}" unless cm["exit_code"] == 0

          f_samples << fm["peak_rss_kib"].to_i
          c_samples << cm["peak_rss_kib"].to_i
        end
        fmed = median(f_samples)
        cmed = median(c_samples)
        ratio = cmed > 0 ? (fmed / cmed).round(2) : 0.0
        $stdout.puts format(
          "EMPTY %-20s filc=%8d KiB (%6.1f MiB) | clang=%7d KiB (%5.1f MiB) | ratio=%6.2fx",
          c[:label], fmed.round, fmed / 1024.0, cmed.round, cmed / 1024.0, ratio
        )
      end

      $stdout.puts "\n--- [3/6] /proc/self/smaps_rollup, Top-12 groups & Top-20 Ruby [anon] VMAs ---"
      lua_smaps = 'local function p(f) local h=io.open(f,"r"); if h then io.write(h:read("*a")); h:close() end end; ' \
                  'io.write("===ROLLUP===\n"); p("/proc/self/smaps_rollup"); io.write("===SMAPS===\n"); p("/proc/self/smaps")'
      py_smaps = 'print("===ROLLUP==="); print(open("/proc/self/smaps_rollup").read(), end=""); ' \
                 'print("===SMAPS==="); print(open("/proc/self/smaps").read(), end="")'
      rb_smaps = 'puts "===ROLLUP==="; print File.read("/proc/self/smaps_rollup"); ' \
                 'puts "===SMAPS==="; print File.read("/proc/self/smaps")'
      php_smaps = 'echo "===ROLLUP===\n"; echo file_get_contents("/proc/self/smaps_rollup"); ' \
                  'echo "===SMAPS===\n"; echo file_get_contents("/proc/self/smaps");'

      smaps_cases = [
        { label: "lua", port: "lua", args: ["-e", lua_smaps], env: {} },
        { label: "python", port: "python", args: ["-c", py_smaps], env: {} },
        { label: "ruby4.0", port: "ruby4.0", args: ["-e", rb_smaps], env: {} },
        { label: "ruby4.0_disable_gems", port: "ruby4.0", args: ["--disable-gems", "-e", rb_smaps], env: {} },
        { label: "php8.5", port: "php8.5", args: ["-r", php_smaps], env: {} },
        { label: "php8.5_untracked", port: "php8.5", args: ["-r", php_smaps], env: { "USE_TRACKED_ALLOC" => "0" } },
        { label: "php8.5_zend_alloc", port: "php8.5", args: ["-r", php_smaps], env: { "USE_ZEND_ALLOC" => "1" } }
      ]

      smaps_cases.each do |sc|
        %w[filc clang].each do |side|
          bin = side == "filc" ? filc_bin_for.call(sc[:port]) : refs[sc[:port]]["bin"]
          env = (side == "filc" ? filc_env_for.call(sc[:port]) : ref_env_for.call(sc[:port])).merge(sc[:env])
          out, err, st = Open3.capture3(env, bin, *sc[:args])
          unless st.success? && out.include?("===ROLLUP===") && out.include?("===SMAPS===")
            $stdout.puts "SMAPS #{sc[:label]} [#{side}] FAILED rc=#{st.exitstatus}: #{err.lines.first(5).join.strip}"
            next
          end
          rollup_part = out.split("===ROLLUP===\n", 2).last.split("===SMAPS===\n", 2).first
          smaps_part = out.split("===SMAPS===\n", 2).last
          rk = parse_smaps_rollup_kv(rollup_part)
          $stdout.puts format(
            "\nSMAPS %s [%s]: Rss=%d KiB (%.1f MiB) Pss=%d KiB Anon=%d KiB (%.1f MiB) PrivDirty=%d KiB PrivClean=%d KiB ShClean=%d KiB",
            sc[:label], side,
            rk["Rss"].to_i, rk["Rss"].to_i / 1024.0, rk["Pss"].to_i,
            rk["Anonymous"].to_i, rk["Anonymous"].to_i / 1024.0,
            rk["Private_Dirty"].to_i, rk["Private_Clean"].to_i, rk["Shared_Clean"].to_i
          )
          parse_smaps_summary(smaps_part).first(12).each do |g|
            $stdout.puts format(
              "  %-32s rss=%8d KiB (%6.1f MiB) anon=%8d KiB pdirty=%8d KiB shclean=%7d KiB vmas=%3d",
              g["name"][0, 32], g["rss_kib"], g["rss_kib"] / 1024.0,
              g["anonymous_kib"], g["private_dirty_kib"], g["shared_clean_kib"], g["vmas"]
            )
          end
          if side == "filc" && (sc[:label] == "ruby4.0" || sc[:label] == "ruby4.0_disable_gems")
            anon_vmas = parse_smaps_anon_vmas(smaps_part)
            tot_sz = anon_vmas.sum { |v| v["size_kib"] }
            tot_rss = anon_vmas.sum { |v| v["rss_kib"] }
            tot_pd = anon_vmas.sum { |v| v["private_dirty_kib"] }
            $stdout.puts format(
              "  TOP-20 [anon] VMAs (%s): total=%d vmas, virtual=%d KiB (%.1f MiB), rss=%d KiB (%.1f MiB), pdirty=%d KiB (%.1f MiB)",
              sc[:label], anon_vmas.length, tot_sz, tot_sz / 1024.0, tot_rss, tot_rss / 1024.0, tot_pd, tot_pd / 1024.0
            )
            anon_vmas.sort_by { |v| [-v["rss_kib"], -v["size_kib"], v["range"]] }.first(20).each_with_index do |v, idx|
              $stdout.puts format(
                "    #%02d %-27s %-4s size=%8d KiB (%6.1f MiB) rss=%8d KiB (%6.1f MiB) pdirty=%8d KiB thp=%6d KiB flags=%s",
                idx + 1, v["range"], v["perms"], v["size_kib"], v["size_kib"] / 1024.0,
                v["rss_kib"], v["rss_kib"] / 1024.0, v["private_dirty_kib"], v["anon_huge_kib"], v["vm_flags"]
              )
            end
            huge_virtual = anon_vmas.select { |v| v["size_kib"] >= 16_384 }.sort_by { |v| [-v["size_kib"], v["range"]] }
            unless huge_virtual.empty?
              $stdout.puts "  LARGE VIRTUAL [anon] VMAs (>=16 MiB, #{sc[:label]}):"
              huge_virtual.first(10).each do |v|
                $stdout.puts format(
                  "    VMA %-27s %-4s size=%8d KiB (%6.1f MiB) rss=%8d KiB (%6.1f MiB) pdirty=%8d KiB thp=%6d KiB",
                  v["range"], v["perms"], v["size_kib"], v["size_kib"] / 1024.0,
                  v["rss_kib"], v["rss_kib"] / 1024.0, v["private_dirty_kib"], v["anon_huge_kib"]
                )
              end
            end
          end
        end
      end

      $stdout.puts "\n--- [4/6] Fil-C FUGC_VERBOSE=2 breakdown on empty startup and representative workloads ---"
      wdir = File.join(repo_root, "benchmarks", "workloads")
      fugc_cases = [
        { label: "lua_empty", port: "lua", args: ["-e", ""], env: {} },
        { label: "python_empty", port: "python", args: ["-c", ""], env: {} },
        { label: "ruby_empty", port: "ruby4.0", args: ["-e", ""], env: {} },
        { label: "ruby_disable_gems", port: "ruby4.0", args: ["--disable-gems", "-e", ""], env: {} },
        { label: "php_empty", port: "php8.5", args: ["-r", ""], env: {} },
        { label: "ruby_fannkuch", port: "ruby4.0", args: [File.join(wdir, "fannkuch.rb")], env: {} },
        { label: "ruby_fannkuch_nogems", port: "ruby4.0", args: ["--disable-gems", File.join(wdir, "fannkuch.rb")], env: {} },
        { label: "ruby_binarytrees", port: "ruby4.0", args: [File.join(wdir, "binarytrees.rb")], env: {} },
        { label: "php_fannkuch", port: "php8.5", args: [File.join(wdir, "fannkuch.php")], env: {} },
        { label: "php_fannkuch_zend", port: "php8.5", args: [File.join(wdir, "fannkuch.php")], env: { "USE_ZEND_ALLOC" => "1" } }
      ]
      fugc_cases.each do |fc|
        m = measure_once(
          measure_bin: measure_bin,
          cmd: [filc_bin_for.call(fc[:port]), *fc[:args]],
          env: filc_env_for.call(fc[:port]).merge(fc[:env]).merge("FUGC_VERBOSE" => "2"),
          cpus: cpus, use_taskset: use_taskset, tmp_dir: m_tmp
        )
        fugc_lines = m["stderr"].to_s.lines.select { |l| l.include?("fugc:") }
        sample_tail = fugc_lines.last(8).map(&:strip).join(" | ")
        $stdout.puts format(
          "FUGC2 %-22s rc=%d wall=%.3fs cpu=%.3fs peak_rss=%8d KiB (%6.1f MiB) cycles=%d | tail: %s",
          fc[:label], m["exit_code"], m["wall_s"].to_f, m["cpu_s"].to_f, m["peak_rss_kib"].to_i,
          m["peak_rss_kib"].to_i / 1024.0, fugc_lines.length, sample_tail
        )
      end

      $stdout.puts "\n--- [5/6] Ruby Fil-C CPU profile (perf with FUGC_VERBOSE=3 phase fallback) ---"
      perf_workloads = [
        { label: "ruby_fannkuch", args: [File.join(wdir, "fannkuch.rb")] },
        { label: "ruby_binarytrees", args: [File.join(wdir, "binarytrees.rb")] }
      ]
      perf_event = nil
      perf_status = "not found in PATH"
      perf_path = find_executable_in_path("perf")
      if perf_path
        probe_data = File.join(m_tmp, "perf-probe.data")
        %w[cycles task-clock].each do |ev|
          _, perr, pst = Open3.capture3(perf_path, "record", "-e", ev, "-F", "99", "-o", probe_data, "--", "/bin/true")
          if pst.success? && File.exist?(probe_data)
            perf_event = ev
            perf_status = "OK (event=#{ev})"
            break
          else
            perf_status = "event=#{ev} rc=#{pst.exitstatus}: #{perr.lines.first(2).map(&:strip).join(' ')}"
          end
        end
      end
      $stdout.puts "PERF PROBE: #{perf_status}"

      if perf_event
        perf_workloads.each do |pw|
          pdata = File.join(m_tmp, "perf-#{pw[:label]}.data")
          base_cmd = [filc_bin_for.call("ruby4.0"), *pw[:args]]
          full_cmd = use_taskset ? ["taskset", "-c", cpus, *base_cmd] : base_cmd
          stat_cmd = [perf_path, "stat", "-e", "task-clock,context-switches,page-faults,minor-faults,major-faults", "--", *full_cmd]
          _, serr, sst = Open3.capture3(filc_env_for.call("ruby4.0"), *stat_cmd)
          $stdout.puts "\nPERF STAT #{pw[:label]} (rc=#{sst.exitstatus}):"
          serr.lines.first(25).each { |l| $stdout.puts "  #{l.rstrip}" }

          rec_cmd = [perf_path, "record", "-e", perf_event, "-F", "99", "-o", pdata, "--", *full_cmd]
          _, rerr, rst = Open3.capture3(filc_env_for.call("ruby4.0"), *rec_cmd)
          if rst.success? && File.exist?(pdata)
            rep_out, rep_err, rep_st = Open3.capture3(
              perf_path, "report", "-i", pdata, "--stdio", "--no-children", "--percent-limit", "0.5"
            )
            $stdout.puts "PERF REPORT #{pw[:label]} (event=#{perf_event}, top 35 lines):"
            if rep_st.success?
              rep_out.lines.reject { |l| l.start_with?("#") && !l.include?("Overhead") && !l.include?("Samples") }.first(35).each do |l|
                $stdout.puts "  #{l.rstrip}"
              end
            else
              $stdout.puts "  perf report failed rc=#{rep_st.exitstatus}: #{rep_err.lines.first(3).join.strip}"
            end
          else
            $stdout.puts "PERF RECORD #{pw[:label]} failed rc=#{rst.exitstatus}: #{rerr.lines.first(3).join.strip}"
          end
        end
      end

      # Always include FUGC_VERBOSE=3 phase breakdown on ruby_empty + the 2 Ruby workloads
      # (serves as guaranteed fallback when perf is unavailable and complements perf with exact GC phase ms).
      $stdout.puts "\nFUGC_VERBOSE=3 phase breakdown (ruby_empty, ruby_fannkuch, ruby_binarytrees):"
      [
        { label: "ruby_empty", args: ["-e", ""] },
        *perf_workloads
      ].each do |pw|
        m = measure_once(
          measure_bin: measure_bin,
          cmd: [filc_bin_for.call("ruby4.0"), *pw[:args]],
          env: filc_env_for.call("ruby4.0").merge("FUGC_VERBOSE" => "3"),
          cpus: cpus, use_taskset: use_taskset, tmp_dir: m_tmp
        )
        phase_lines = m["stderr"].to_s.lines.select do |l|
          l.include?("fugc:") && (l.include?("completed cycle") || l.include?("marking took") || l.include?("handshake") || l.include?("triggering") || l.include?("starting cycle"))
        end
        $stdout.puts format(
          "  FUGC3 %-18s rc=%d wall=%.3fs cpu=%.3fs peak_rss=%d KiB (%d phase lines):",
          pw[:label], m["exit_code"], m["wall_s"].to_f, m["cpu_s"].to_f, m["peak_rss_kib"].to_i, phase_lines.length
        )
        phase_lines.last(30).each { |l| $stdout.puts "    #{l.strip}" }
      end

      $stdout.puts "\n--- [6/6] Linux PAGEMAP_SCAN & MADV_PAGEOUT kernel probe ---"
      $stdout.puts probe_pagemap_scan(host_clang, m_tmp)
    end

    $stdout.puts "\n=== INTERPRETER RSS DIAGNOSTICS COMPLETE ==="
    $stdout.flush
    0
  end

  def methodology_metadata(cpus:, reps:, prewarm_pagecache: false)
    {
      "distribution" => "filc-patches (unofficial Fil-C distribution)",
      "environment_note" => "Measured on a dedicated x86-64 KVM VM; alternating AB/BA runs with median summary mitigate host drift.",
      "cpu_pinning" => "taskset -c #{cpus}",
      "protocol" => "1 unmeasured warmup per side, then #{reps} interleaved AB/BA repetitions per workload.",
      "pagecache_prewarm" => prewarm_pagecache == true,
      "metrics" => "Fil-C/clang median ratio for wall time, CPU time (ru_utime + ru_stime), and peak RSS (wait4 ru_maxrss); GC pause percentiles recorded separately.",
      "overhead_index" => "Equal-weighted geometric mean across the 6 timing groups normalized to 0.1.10 = 100 (lower is better).",
      "interpreter_notes" => {
        "lua" => "Unmodified upstream Lua 5.4.7 built identically (-O2, no -g) on both Fil-C and host clang.",
        "python" => "CPython 3.12.16 built with identical minimal flags (-O2, --disable-test-modules --without-ensurepip, optional external C extensions disabled via py_cv_module_*=n/a) on both sides; Fil-C additionally requires --without-pymalloc --without-freelists and portable C dtoa (ac_cv_gcc_asm_for_*=no).",
        "ruby" => "Ruby 4.0.10 built with identical minimal flags (-O2, --disable-yjit --disable-zjit --without-gmp --with-ext=json,json/*,monitor,stringio) on both sides; Fil-C additionally uses its modular Fil-C GC backend (gc/filc/filc_gc.c) and ac_cv_func___builtin_setjmp=no.",
        "php" => "PHP 8.5.13 built with identical minimal CLI flags (-O2, --disable-all --disable-cgi --disable-phpdbg --disable-fiber-asm --without-pcre-jit --disable-opcache-jit --disable-huge-code-pages) on both sides; Fil-C additionally uses its tracked system allocator (USE_ZEND_ALLOC=0), portable C FPU paths (php_cv_have_fpu_inline_asm_x86=no), and the call VM (php_cv_preserve_none=no, while host clang retains its default preserve_none tailcall VM)."
      }
    }
  end

  def main(argv)
    opts = {
      version: ENV["FILC_BENCH_VERSION"],
      source: ENV.fetch("FILC_BENCH_SOURCE", "build"),
      release_dir: ENV["FILC_BENCH_RELEASE_DIR"],
      toolchain_dir: ENV["FILC_BENCH_TOOLCHAIN_DIR"],
      ports_cache_dir: ENV.fetch("FILC_PORTS_CACHE_DIR", File.join(Dir.pwd, ".work", "ports-src")),
      src_cache_dir: ENV.fetch("FILC_SRC_CACHE_DIR", File.join(Dir.pwd, ".work", "src")),
      ref_cache_dir: ENV.fetch("FILC_BENCH_REF_CACHE_DIR", File.join(Dir.pwd, ".work", "bench-ref")),
      output_dir: ENV.fetch("FILC_BENCH_OUTPUT_DIR", File.join(Dir.pwd, ".work", "benchmarks")),
      work_dir: nil,
      cpus: ENV.fetch("FILC_BENCH_CPUS", DEFAULT_CPUS),
      use_taskset: true,
      reps: Integer(ENV.fetch("FILC_BENCH_REPS", DEFAULT_REPS.to_s), 10),
      baseline_version: ENV.fetch("FILC_BENCH_BASELINE", DEFAULT_BASELINE),
      container_image: ENV.fetch("FILC_BENCH_CONTAINER_IMAGE", "unknown"),
      groups: ENV["FILC_BENCH_GROUPS"],
      host_clang: ENV.fetch("HOST_CC", "clang"),
      host_clangxx: ENV.fetch("HOST_CXX", "clang++"),
      jobs: Integer(ENV.fetch("FILC_PORTS_JOBS", Etc.nprocessors.to_s), 10),
      diagnose_rss: ENV["FILC_BENCH_DIAGNOSE_RSS"] == "1",
      build_interpreters_only: ENV["FILC_BENCH_BUILD_ONLY"] == "1",
      prewarm_pagecache: ENV["FILC_BENCH_PREWARM_PAGECACHE"] == "1"
    }

    OptionParser.new do |o|
      o.banner = "Usage: scripts/bench-filc.rb --version LABEL [options]"
      o.on("--version LABEL", "Version label (e.g. 0.1.10 or bump-50133d7e)") { |v| opts[:version] = v }
      o.on("--source MODE", "Toolchain source: release | build | existing") { |v| opts[:source] = v }
      o.on("--release-dir DIR", "Local release dir (default $FILC_RELEASE_ARCHIVE_DIR/<version>)") { |v| opts[:release_dir] = v }
      o.on("--toolchain-dir DIR", "Existing toolchain dir when --source existing") { |v| opts[:toolchain_dir] = v }
      o.on("--ports-cache-dir DIR", "Port tarball cache dir") { |v| opts[:ports_cache_dir] = v }
      o.on("--src-cache-dir DIR", "Git source cache dir") { |v| opts[:src_cache_dir] = v }
      o.on("--ref-cache-dir DIR", "Host-clang interpreter reference cache dir") { |v| opts[:ref_cache_dir] = v }
      o.on("--output-dir DIR", "Versioned JSON output directory") { |v| opts[:output_dir] = v }
      o.on("--work-dir DIR", "Scratch work directory") { |v| opts[:work_dir] = v }
      o.on("--cpus SPEC", "taskset CPU affinity list (default 0-3)") { |v| opts[:cpus] = v }
      o.on("--no-taskset", "Disable taskset CPU pinning (non-Linux tests only)") { opts[:use_taskset] = false }
      o.on("--reps N", Integer, "Measured repetitions per side (>= 3, default 5)") { |v| opts[:reps] = v }
      o.on("--baseline-version VER", "Baseline version for Overhead-Index (default 0.1.10)") { |v| opts[:baseline_version] = v }
      o.on("--container-image IMG", "Pinned container image digest recorded in JSON") { |v| opts[:container_image] = v }
      o.on("--groups LIST", "Comma-separated timing groups subset") { |v| opts[:groups] = v }
      o.on("--host-clang PATH", "Host C compiler (default clang)") { |v| opts[:host_clang] = v }
      o.on("--host-clangxx PATH", "Host C++ compiler (default clang++)") { |v| opts[:host_clangxx] = v }
      o.on("--jobs N", Integer, "Parallel build jobs") { |v| opts[:jobs] = v }
      o.on("--diagnose-rss", "Run fast interpreter startup RSS & smaps diagnostics instead of full benchmark") { opts[:diagnose_rss] = true }
      o.on("--build-interpreters-only", "Build/cache all 4 symmetric interpreters on both sides and run smoke parity checks without timed measurements") { opts[:build_interpreters_only] = true }
      o.on("--prewarm-pagecache", "Read all installed toolchain, interpreter, and workload ELF/shared-library files into OS page cache before measurements") { opts[:prewarm_pagecache] = true }
    end.parse!(argv)

    raise BenchmarkError, "--version is required" if opts[:version].nil? || opts[:version].strip.empty?
    raise BenchmarkError, "--reps must be >= 3" if opts[:reps] < 3

    repo_root = File.expand_path("..", __dir__)
    version = opts[:version].strip
    work_dir = File.expand_path(opts[:work_dir] || File.join(repo_root, ".work", "bench-#{version}"))
    FileUtils.mkdir_p(work_dir)
    FilcBench.error_log_dir = opts[:output_dir]

    selected_groups = if opts[:groups] && !opts[:groups].strip.empty?
                        g = opts[:groups].split(/[,\s]+/).reject(&:empty?)
                        bad = g - TIMING_GROUPS
                        raise BenchmarkError, "unknown groups: #{bad.join(', ')}" unless bad.empty?

                        g
                      else
                        TIMING_GROUPS.dup
                      end

    host_clang_ver = host_clang_version(opts[:host_clang])
    machine = collect_machine_info(
      cpus: opts[:use_taskset] ? opts[:cpus] : "unpinned",
      container_image: opts[:container_image],
      host_clang_ver: host_clang_ver
    )

    tc_info = case opts[:source]
              when "release"
                rel_base = ENV["FILC_RELEASE_ARCHIVE_DIR"]
                rel_dir = opts[:release_dir] || (rel_base && File.join(rel_base, version))
                raise BenchmarkError, "--release-dir or FILC_RELEASE_ARCHIVE_DIR is required for --source release" if rel_dir.nil? || rel_dir.empty?

                verify_and_extract_release!(rel_dir, File.join(work_dir, "release-toolchain"))
              when "build"
                tc_dir = File.join(work_dir, "toolchain")
                run_cmd!([File.join(repo_root, "scripts", "build-toolchain"), tc_dir], chdir: repo_root, label: "build-toolchain")
                run_cmd!([File.join(repo_root, "scripts", "test-toolchain"), tc_dir, File.join(work_dir, "toolchain-report.txt")],
                         chdir: repo_root, label: "test-toolchain")
                describe_built_toolchain(tc_dir, repo_root)
              when "existing"
                raise BenchmarkError, "--toolchain-dir is required for --source existing" if opts[:toolchain_dir].nil?

                describe_built_toolchain(File.expand_path(opts[:toolchain_dir]), repo_root)
              else
                raise BenchmarkError, "unsupported --source: #{opts[:source]}"
              end

    # Compile preflight BEFORE building any interpreter ports (~35-40 min).
    # Aborts immediately if any C/C++ workload fails on Fil-C or host clang,
    # or if any interpreter workload script is missing or invalid.
    measure_bin = compile_measure_exec(repo_root, opts[:host_clang], work_dir)
    if opts[:diagnose_rss]
      return run_interpreter_rss_diagnostics!(
        repo_root: repo_root,
        tc_info: tc_info,
        host_clang: opts[:host_clang],
        host_clangxx: opts[:host_clangxx],
        host_clang_ver: host_clang_ver,
        ports_cache_dir: opts[:ports_cache_dir],
        ref_cache_dir: opts[:ref_cache_dir],
        jobs: opts[:jobs],
        container_image: opts[:container_image],
        measure_bin: measure_bin,
        cpus: opts[:cpus],
        use_taskset: opts[:use_taskset],
        work_dir: work_dir,
        version: version,
        prewarm_pagecache: opts[:prewarm_pagecache]
      )
    end

    if opts[:build_interpreters_only]
      up_dir, = fetch_and_verify_upstream_benchmarks!(repo_root, work_dir, opts[:src_cache_dir])
      interp_specs = build_interpreter_specs(
        repo_root: repo_root,
        tc_info: tc_info,
        up_dir: up_dir,
        host_clang: opts[:host_clang],
        host_clangxx: opts[:host_clangxx],
        host_clang_ver: host_clang_ver,
        ports_cache_dir: opts[:ports_cache_dir],
        ref_cache_dir: opts[:ref_cache_dir],
        jobs: opts[:jobs],
        container_image: opts[:container_image],
        work_dir: work_dir
      )
      run_interpreter_smoke!(specs: interp_specs, panic_dir: opts[:output_dir], version: version)
      $stdout.puts "BUILD_INTERPRETERS_ONLY PASS: built/cached #{INTERPRETER_PORTS.length} symmetric interpreters and verified #{interp_specs.length} workloads (Fil-C + host clang parity)"
      $stdout.flush
      return 0
    end

    up_dir, up_pins = fetch_and_verify_upstream_benchmarks!(repo_root, work_dir, opts[:src_cache_dir])

    specs = run_compile_preflight!(
      repo_root: repo_root,
      tc_info: tc_info,
      up_dir: up_dir,
      work_dir: work_dir,
      host_clang: opts[:host_clang],
      host_clangxx: opts[:host_clangxx],
      selected_groups: selected_groups,
      panic_dir: opts[:output_dir],
      version: version
    )

    if selected_groups.include?("interpreters")
      interp_specs = build_interpreter_specs(
        repo_root: repo_root,
        tc_info: tc_info,
        up_dir: up_dir,
        host_clang: opts[:host_clang],
        host_clangxx: opts[:host_clangxx],
        host_clang_ver: host_clang_ver,
        ports_cache_dir: opts[:ports_cache_dir],
        ref_cache_dir: opts[:ref_cache_dir],
        jobs: opts[:jobs],
        container_image: opts[:container_image],
        work_dir: work_dir
      )
      run_interpreter_smoke!(specs: interp_specs, panic_dir: opts[:output_dir], version: version)
      specs.concat(interp_specs)
    end

    ref_fp = compute_reference_fingerprint(
      repo_root: repo_root,
      host_clang_ver: host_clang_ver,
      container_image: opts[:container_image],
      selected_groups: selected_groups
    )

    $stdout.puts "=== Fil-C Performance Benchmark (#{version}, source=#{opts[:source]}, reps=#{opts[:reps]}, cpus=#{opts[:cpus]}) ==="
    $stdout.puts "Toolchain SHA256: #{tc_info['toolchain_sha256']}"
    $stdout.puts "Host clang:       #{host_clang_ver}"
    $stdout.puts "Reference FP:     #{ref_fp['fingerprint']}"
    $stdout.flush

    pagecache_prewarm = if opts[:prewarm_pagecache]
                          pw_targets = collect_prewarm_targets(
                            tc_info: tc_info,
                            specs: specs,
                            extra_roots: [measure_bin]
                          )
                          pw_info = prewarm_pagecache!(pw_targets)
                          $stdout.puts format(
                            "PAGE_CACHE_PREWARM: read %d ELF/shared-library files (%.1f MiB) in %.3fs",
                            pw_info["files_read"], pw_info["bytes_read"] / (1024.0 * 1024.0), pw_info["duration_s"]
                          )
                          $stdout.flush
                          pw_info
                        else
                          { "enabled" => false }
                        end

    workload_results = []
    Dir.mktmpdir("bench-metrics-", work_dir) do |m_tmp|
      specs.each do |spec|
        res = measure_workload(
          spec,
          measure_bin: measure_bin,
          reps: opts[:reps],
          cpus: opts[:cpus],
          use_taskset: opts[:use_taskset],
          tmp_dir: m_tmp,
          panic_dir: opts[:output_dir],
          version: version
        )
        workload_results << res
        $stdout.puts format(
          "BENCH %-22s [%-12s] wall=%.4fs/%.4fs (%.3fx) cpu=%.4fs/%.4fs (%.3fx) rss=%d/%d KiB (%.3fx)",
          res["name"], res["group"],
          res.dig("filc", "wall_s", "median"), res.dig("clang", "wall_s", "median"), res.dig("ratio", "wall_time"),
          res.dig("filc", "cpu_s", "median"), res.dig("clang", "cpu_s", "median"), res.dig("ratio", "cpu_time") || 0.0,
          res.dig("filc", "peak_rss_kib", "median"), res.dig("clang", "peak_rss_kib", "median"), res.dig("ratio", "peak_rss")
        )
        if res["gc_pause_us"]
          gp = res["gc_pause_us"]
          $stdout.puts format(
            "  GC_PAUSE_US filc[p50=%.1f p95=%.1f p99=%.1f p999=%.1f max=%.1f] clang[p50=%.1f p95=%.1f p99=%.1f p999=%.1f max=%.1f]",
            gp.dig("filc", "p50_us", "median"), gp.dig("filc", "p95_us", "median"),
            gp.dig("filc", "p99_us", "median"), gp.dig("filc", "p999_us", "median"), gp.dig("filc", "max_us", "median"),
            gp.dig("clang", "p50_us", "median"), gp.dig("clang", "p95_us", "median"),
            gp.dig("clang", "p99_us", "median"), gp.dig("clang", "p999_us", "median"), gp.dig("clang", "max_us", "median")
          )
        end
        $stdout.flush
      end
    end

    now_utc = Time.now.utc
    run_id = "#{version}-#{now_utc.strftime('%Y%m%dT%H%M%SZ')}-#{ENV['CI_PIPELINE_NUMBER'] || Process.pid}"
    is_baseline = (version == opts[:baseline_version])
    baseline_info = if is_baseline
                      nil
                    else
                      read_baseline_reference(
                        opts[:output_dir],
                        opts[:baseline_version],
                        current_host_clang_ver: host_clang_ver,
                        current_container_image: opts[:container_image],
                        current_reference_fingerprint: ref_fp["fingerprint"]
                      )
                    end
    agg = aggregate_results(
      workload_results,
      baseline_info: baseline_info,
      is_baseline: is_baseline,
      current_run_id: run_id,
      baseline_version: opts[:baseline_version]
    )

    if agg.dig("overall", "reference_changed")
      mm = agg.dig("overall", "reference_mismatch") || {}
      $stderr.puts(
        "WARNING: reference fingerprint changed relative to baseline #{opts[:baseline_version]} " \
        "(latest_run_id=#{agg.dig('overall', 'baseline_run_id')}, reason=#{mm['reason']}). " \
        "baseline_fp=#{mm['baseline_reference_fingerprint'].inspect} vs current_fp=#{mm['current_reference_fingerprint'].inspect}; " \
        "baseline_clang=#{mm['baseline_host_clang_version'].inspect} vs current_clang=#{mm['current_host_clang_version'].inspect}; " \
        "baseline_image=#{mm['baseline_container_image'].inspect} vs current_image=#{mm['current_container_image'].inspect}. " \
        "Overhead-Index set to null (reference_changed=true); #{opts[:baseline_version]} must be re-measured with matching reference_fingerprint before publishing."
      )
    end

    git_head, = run_cmd!(["git", "-C", repo_root, "rev-parse", "HEAD"], label: "git rev-parse HEAD")
    run_record = {
      "run_id" => run_id,
      "timestamp_utc" => now_utc.iso8601,
      "ci_pipeline_number" => ENV["CI_PIPELINE_NUMBER"],
      "git_commit" => git_head.strip,
      "version" => version,
      "comparable" => true,
      "reference_fingerprint" => ref_fp["fingerprint"],
      "reference_fingerprint_components" => ref_fp["components"],
      "baseline_version" => opts[:baseline_version],
      "baseline_run_id" => agg.dig("overall", "baseline_run_id"),
      "reference_changed" => agg.dig("overall", "reference_changed"),
      "toolchain" => tc_info.reject { |k, _| %w[pizfix interp_pizfix clang clangxx ar ranlib nm].include?(k) },
      "interpreter_builds" => selected_groups.include?("interpreters") ? interpreter_build_flags_summary(repo_root) : {},
      "upstream_benchmark_pins" => up_pins,
      "machine" => machine,
      "methodology" => methodology_metadata(
        cpus: opts[:use_taskset] ? opts[:cpus] : "unpinned",
        reps: opts[:reps],
        prewarm_pagecache: opts[:prewarm_pagecache]
      ),
      "pagecache_prewarm" => pagecache_prewarm,
      "reps" => opts[:reps],
      "groups" => agg["groups"],
      "overall" => agg["overall"].merge("reference_fingerprint" => ref_fp["fingerprint"]),
      "workloads" => workload_results
    }

    out_path, seq = append_versioned_json!(opts[:output_dir], version, run_record)
    marked = mark_legacy_runs_non_comparable!(opts[:output_dir], current_reference_fingerprint: ref_fp["fingerprint"])
    $stdout.puts "Marked legacy/non-comparable runs in: #{marked.join(', ')}" unless marked.empty?
    $stdout.puts "\n=== BENCHMARK SUMMARY (#{version}, run_id=#{run_id}, run_seq=#{seq}) ==="
    $stdout.puts "Overall wall_time_factor: #{agg.dig('overall', 'wall_time_factor')}x"
    $stdout.puts "Overall cpu_time_factor:  #{agg.dig('overall', 'cpu_time_factor')}x"
    $stdout.puts "Overall peak_rss_factor:  #{agg.dig('overall', 'peak_rss_factor')}x"
    $stdout.puts "Overhead-Index (#{opts[:baseline_version]}=100, lower=better): #{agg.dig('overall', 'overhead_index').inspect} (reference_changed=#{agg.dig('overall', 'reference_changed')}, baseline_run_id=#{agg.dig('overall', 'baseline_run_id').inspect})"
    $stdout.puts "JSON written (append-only): #{out_path}"
    0
  end
end

exit(FilcBench.main(ARGV)) if $PROGRAM_NAME == __FILE__
