#!/usr/bin/env ruby
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# frozen_string_literal: true

require "digest"
require "json"
require "open3"
require "tmpdir"

module PortSource
  PUBLIC_KEY = File.expand_path("../ports/ports-pubkey.pub", __dir__)

  module_function

  def download(url, target, mirror: false)
    args = %w[curl -q -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300]
    args += %w[--proto =https --proto-redir =https] if mirror
    _, error, status = Open3.capture3(*args, "-o", target, "--", url)
    raise "curl failed for #{url}: #{error.strip}" unless status.success? || (!mirror && [6, 7, 22, 28, 52, 56].include?(status.exitstatus))

    status.success?
  end

  def previous_package(port)
    channel = ENV.fetch("FILC_PORTS_PREVIOUS_CHANNEL", "0.1.15")
    arch = ENV.fetch("FILC_PORTS_ARCH", "x86_64-linux")
    base = ENV.fetch("FILC_PORTS_BASE_URL", "https://filc.connected.link").delete_suffix("/")
    unless channel.match?(/\A\d+\.\d+\.\d+\z/) && arch.match?(/\A[a-z0-9_]+-linux\z/) && base.start_with?("https://")
      raise "invalid previous channel URL"
    end
    root = "#{base}/ports/#{channel}/#{arch}"
    Dir.mktmpdir("filc-source-index-") do |dir|
      index = File.join(dir, "index.json")
      signature = "#{index}.minisig"
      download("#{root}/index.json", index, mirror: true)
      download("#{root}/index.json.minisig", signature, mirror: true)
      _, _, status = Open3.capture3("minisign", "-Vm", index, "-x", signature, "-p", PUBLIC_KEY)
      raise "invalid signature on previous port index" unless status.success?

      doc = JSON.parse(File.read(index))
      raise "wrong previous port channel" unless doc["channel"] == channel && doc["arch"] == arch

      [root, doc.fetch("packages").fetch(port, {})]
    end
  end

  def source_url(root, source)
    path = source.fetch("path")
    raise "invalid source path in previous port index" unless path.match?(%r{\Asrc/[A-Za-z0-9][A-Za-z0-9_.+~-]*\z})

    "#{root}/#{path}"
  end

  def previous_url(port, expected)
    root, entry = previous_package(port)
    source = [entry["source"], *Array(entry["extra_sources"])].compact.find { |item| item["sha256"] == expected }
    raise "no matching SHA-256 for #{port} in the previous port index" unless source

    source_url(root, source)
  end

  def previous_elts_proof(port, meta)
    root, entry = previous_package(port)
    extras = Array(entry["extra_sources"])
    unless entry["version"] == meta["VERSION"] && entry.dig("source", "sha256") == meta["UPSTREAM_SHA256"] &&
           extras.any? { |item| item["kind"] == "debian_tarball" && item["sha256"] == meta["DEBIAN_TARBALL_SHA256"] }
      raise "no matching ELTS release for #{port} in the previous port index"
    end
    Dir.mktmpdir("filc-source-proof-") do |dir|
      %w[debian_inrelease debian_sources].map do |kind|
        proof = extras.find { |item| item["kind"] == kind }
        raise "missing #{kind} for #{port}" unless proof

        path = File.join(dir, kind)
        download(source_url(root, proof), path, mirror: true)
        bytes = File.binread(path)
        raise "SHA-256 mismatch for #{port} #{kind}" unless Digest::SHA256.hexdigest(bytes) == proof.fetch("sha256")

        bytes
      end
    end
  end

  def fetch(port, url, expected, target)
    raise "invalid source SHA-256 for #{port}" unless expected.match?(/\A[0-9a-f]{64}\z/)

    tmp = "#{target}.part.#{Process.pid}.#{Thread.current.object_id}"
    unless download(url, tmp)
      mirror = previous_url(port, expected)
      warn "Using verified previous channel source for #{port}: #{mirror}"
      download(mirror, tmp, mirror: true)
    end
    actual = Digest::SHA256.file(tmp).hexdigest
    raise "SHA-256 mismatch for #{port}: expected #{expected}, got #{actual}" unless actual == expected

    File.rename(tmp, target)
  ensure
    File.unlink(tmp) if tmp && File.exist?(tmp)
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    PortSource.fetch(*ARGV)
  rescue StandardError => e
    warn "error: #{e.message}"
    exit 1
  end
end
