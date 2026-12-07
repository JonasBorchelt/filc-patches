#!/usr/bin/env bash
# Smoke-test and drop-in acceptance test for a built filc-ruby Docker image.
#
# Usage: docker/ruby/smoke.sh <image-ref> <ruby-series> [variant]
# Example: docker/ruby/smoke.sh jonasborchelt/filc-ruby:3.3-slim 3.3 slim

set -euo pipefail

IMAGE="${1:?usage: smoke.sh <image-ref> <ruby-series> [variant]}"
RUBY_SERIES="${2:?usage: smoke.sh <image-ref> <ruby-series> [variant]}"
VARIANT="${3:-slim}"
RUBY_SERIES_RE="${RUBY_SERIES//./\\.}"

echo "=== Smoke-testing ${IMAGE} (Ruby ${RUBY_SERIES}, variant=${VARIANT}) ==="

set -x

# 1. Verify official docker-library/ruby layout, ENV, symlinks, and runtime hygiene
docker run --rm "${IMAGE}" sh -eux -c '
  ls -la /usr/local/bin/ruby "/usr/local/bin/ruby'"${RUBY_SERIES}"'" /usr/local/bin/gem /usr/local/bin/bundle /usr/local/bin/irb /usr/local/bin/rake
  test -x /usr/local/bin/ruby
  test -x "/usr/local/bin/ruby'"${RUBY_SERIES}"'"
  test -x /usr/local/bin/gem
  test -x /usr/local/bin/bundle
  test -x /usr/local/bin/irb
  test -x /usr/local/bin/rake
  test -x /usr/local/bin/docker-ruby-entrypoint
  test "$RUBY_MAJOR" = "'"${RUBY_SERIES}"'"
  test "$RUBY_SERIES" = "'"${RUBY_SERIES}"'"
  test "$GEM_HOME" = "/usr/local/bundle"
  test "$BUNDLE_SILENCE_ROOT_WARNING" = "1"
  test "$BUNDLE_APP_CONFIG" = "/usr/local/bundle"
  test "$SSL_CERT_FILE" = "/etc/ssl/certs/ca-certificates.crt"
  test -d /usr/local/bundle
  perm="$(stat -c %a /usr/local/bundle)"
  test "$perm" = "1777"
  case "$PATH" in /usr/local/bundle/bin:*) ;; *) exit 1 ;; esac
  # Ensure no compiler toolchain or static archives leaked into the runtime stage
  test ! -e "/opt/filc/${FILC_CHANNEL}/build"
  test -z "$(find /opt/filc -name "*.a" 2>/dev/null)"
'

# 2. Verify entrypoint flag handling, core tool versions, and clean no-JIT behavior
EP_VER="$(docker run --rm "${IMAGE}" --version 2>&1)"
echo "entrypoint --version: ${EP_VER}"
printf '%s\n' "$EP_VER" | head -n 1 | grep -Eq "^ruby ${RUBY_SERIES_RE}\."

EP_EVAL="$(docker run --rm "${IMAGE}" -e 'puts "EP_OK:#{RUBY_VERSION}"' 2>&1)"
echo "entrypoint -e: ${EP_EVAL}"
printf '%s\n' "$EP_EVAL" | grep -Eq "^EP_OK:${RUBY_SERIES_RE}\."

# Rails 7.2+ checks RubyVM::YJIT at boot; verify YJIT (and ZJIT on 4.0+) is cleanly absent and warns instead of crashing
YJIT_OUT="$(docker run --rm "${IMAGE}" ruby --yjit -e 'raise "YJIT unexpectedly defined" if defined?(RubyVM::YJIT); puts "NO_YJIT_OK"' 2>&1)"
echo "ruby --yjit check: ${YJIT_OUT}"
printf '%s\n' "$YJIT_OUT" | grep -Fxq "NO_YJIT_OK"
printf '%s\n' "$YJIT_OUT" | grep -Fqi "without YJIT support"

if [[ "${RUBY_SERIES}" == 4.* ]]; then
  ZJIT_OUT="$(docker run --rm "${IMAGE}" ruby --zjit -e 'raise "ZJIT unexpectedly defined" if defined?(RubyVM::ZJIT); puts "NO_ZJIT_OK"' 2>&1)"
  echo "ruby --zjit check: ${ZJIT_OUT}"
  printf '%s\n' "$ZJIT_OUT" | grep -Fxq "NO_ZJIT_OK"
  printf '%s\n' "$ZJIT_OUT" | grep -Fqi "without ZJIT support"
fi

for tool in ruby "ruby${RUBY_SERIES}" gem bundle irb rake; do
  TOOL_OUT="$(docker run --rm "${IMAGE}" "$tool" --version 2>&1)"
  echo "${tool} --version: ${TOOL_OUT}"
  printf '%s\n' "$TOOL_OUT" | grep -Eq '[0-9]+\.[0-9]+'
  ABS_OUT="$(docker run --rm "${IMAGE}" "/usr/local/bin/${tool}" --version 2>&1)"
  printf '%s\n' "$ABS_OUT" | grep -Eq '[0-9]+\.[0-9]+'
done

# 3. Verify Ruby runtime, stdlib, Fibers, Threads, WeakMap/GC, fork, and Socket IPC
SCRIPT_OUT="$(docker run --rm -i "${IMAGE}" ruby - <<'EOF' 2>&1
require "rbconfig"
require "rubygems"
require "digest"
require "json"
require "openssl"
require "ripper"
require "socket"
require "stringio"
require "strscan"
require "yaml"
require "zlib"

prefix = "/opt/filc/#{ENV.fetch('FILC_CHANNEL')}/pizfix"
topdir = File.realpath(RbConfig::TOPDIR)
raise "topdir mismatch: #{topdir.inspect} != #{prefix.inspect}" unless topdir == File.realpath(prefix)
raise "Gem.default_dir escaped prefix: #{Gem.default_dir.inspect}" unless Gem.default_dir.start_with?("#{topdir}/")
raise "Gem.dir mismatch: #{Gem.dir.inspect}" unless Gem.dir == "/usr/local/bundle"
raise "RUBY_VERSION mismatch: #{RUBY_VERSION}" unless RUBY_VERSION.start_with?("#{ENV.fetch('RUBY_MAJOR')}.")

# Crypto, compression, JSON, YAML, Ripper, StringIO/StringScanner
raise "digest" unless Digest::SHA256.hexdigest("hello\n") == "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"
raise "openssl-digest" unless OpenSSL::Digest::SHA256.hexdigest("hello\n") == "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"
cipher = OpenSSL::Cipher.new("aes-256-gcm").encrypt
key = cipher.random_key
iv = cipher.random_iv
ct = cipher.update("filc-ruby-gcm") + cipher.final
tag = cipher.auth_tag
dec = OpenSSL::Cipher.new("aes-256-gcm").decrypt
dec.key = key
dec.iv = iv
dec.auth_tag = tag
raise "openssl-gcm" unless (dec.update(ct) + dec.final) == "filc-ruby-gcm"

raise "zlib" unless Zlib::Inflate.inflate(Zlib::Deflate.deflate("filc-ruby-zlib")) == "filc-ruby-zlib"
payload = {"ok" => [1, 2, 3], "unicode" => "hällo 日本語"}
raise "json" unless JSON.parse(JSON.generate(payload)) == payload
raise "yaml" unless YAML.safe_load("k: 42\nlist:\n  - a\n  - b\n") == {"k" => 42, "list" => ["a", "b"]}
raise "ripper" unless Ripper.sexp("1 + 2").is_a?(Array)
sio = StringIO.new("hello filc")
raise "stringio" unless sio.read(5) == "hello"
sc = StringScanner.new("abc123")
raise "strscan" unless sc.scan(/[a-z]+/) == "abc" && sc.scan(/\d+/) == "123"

# C-extension stdlib & bundled gems (fiddle, bigdecimal, racc, prism on 3.4+, core Set on 4.0+)
require "fiddle"
raise "fiddle" unless Fiddle::SIZEOF_VOIDP == 8
require "bigdecimal"
raise "bigdecimal" unless (BigDecimal("0.1") + BigDecimal("0.2")) == BigDecimal("0.3")
require "racc/parser"
unless RUBY_VERSION.start_with?("3.3.")
  require "prism"
  raise "prism" unless Prism.parse("1 + 2").success?
  raise "gc-impl" unless GC.config[:implementation] == "filc"
end
if RUBY_VERSION.start_with?("4.")
  raise "set-flatten" unless Set[1, Set[2, 3]].flatten == Set[1, 2, 3]
end

# Fibers (nested + exception propagation)
outer = Fiber.new do |x|
  inner = Fiber.new do |y|
    Fiber.yield(y * 2)
    "inner-done"
  end
  a = inner.resume(x)
  Fiber.yield("step1:#{a}")
  b = inner.resume
  "done:#{b}"
end
raise "fiber1" unless outer.resume(21) == "step1:42"
raise "fiber2" unless outer.resume == "done:inner-done"

# Threads + Queue
q = Queue.new
t = Thread.new { q.push(6 * 7) }
t.join
raise "thread-queue" unless q.pop == 42

# WeakMap + finalizer + documented ObjectSpace NotImplementedError + TracePoint
wm = ObjectSpace::WeakMap.new
obj = Object.new
wm[obj] = "filc"
raise "weakmap-live" unless wm[obj] == "filc"

ObjectSpace.define_finalizer(Object.new, proc {})
[:each_object, :_id2ref].each do |m|
  raised = false
  begin
    m == :each_object ? ObjectSpace.each_object {} : ObjectSpace._id2ref(obj.object_id)
  rescue NotImplementedError
    raised = true
  end
  raise "expected NotImplementedError for ObjectSpace.#{m}" unless raised
end

tp_lines = []
TracePoint.new(:line) { |tp| tp_lines << tp.lineno }.enable do
  _x = 1 + 2
end
raise "tracepoint" if tp_lines.empty?

# Multi-Ractor polymorphic method-cache smoke (atomic cd->cc / cc->klass)
class DockerRactorA; def self.val = 1; end
class DockerRactorB; def self.val = 2; end
class DockerRactorC; def self.val = 3; end
class DockerRactorD; def self.val = 5; end
r_classes = [DockerRactorA, DockerRactorB, DockerRactorC, DockerRactorD].freeze
r_results = 4.times.map do
  Ractor.new(r_classes) do |cs|
    2000.times.sum { cs.sum(&:val) }
  end
end.map { |r| r.respond_to?(:value) ? r.value : r.take }
raise "ractor-cc:#{r_results.inspect}" unless r_results == [22000, 22000, 22000, 22000]

obj = nil
3.times { GC.start }

# Socketpair IPC + fork/waitpid
s1, s2 = UNIXSocket.pair
pid = Process.fork do
  s1.close
  msg = s2.gets.chomp
  s2.puts("echo:#{msg}")
  s2.close
  exit!(0)
end
s2.close
s1.puts("filc-fork")
reply = s1.gets.chomp
s1.close
_, st = Process.waitpid2(pid)
raise "fork-ipc: #{reply.inspect} status=#{st.exitstatus}" unless st.success? && reply == "echo:filc-fork"

puts "FILC_RUBY_DOCKER_SMOKE_OK"
EOF
)"
echo "$SCRIPT_OUT"
printf '%s\n' "$SCRIPT_OUT" | grep -Fxq "FILC_RUBY_DOCKER_SMOKE_OK"

# 4. Offline local gem build + install into GEM_HOME (as non-root user too)
GEM_OUT="$(docker run --rm --user nobody "${IMAGE}" sh -eux -c '
  tmp="$(mktemp -d)"
  trap "rm -rf \"$tmp\"" EXIT
  mkdir -p "$tmp/lib" "$tmp/exe"
  cat > "$tmp/lib/filc_hello.rb" <<'\''RB'\''
module FilcHello
  def self.greet
    "FILC_LOCAL_GEM_OK"
  end
end
RB
  cat > "$tmp/exe/filc-hello" <<'\''RB'\''
#!/usr/bin/env ruby
require "filc_hello"
puts FilcHello.greet
RB
  chmod 0755 "$tmp/exe/filc-hello"
  cat > "$tmp/filc_hello.gemspec" <<'\''SPEC'\''
Gem::Specification.new do |s|
  s.name        = "filc_hello"
  s.version     = "0.1.0"
  s.summary     = "Offline local gem smoke fixture"
  s.authors     = ["Fil-C CI"]
  s.files       = ["lib/filc_hello.rb", "exe/filc-hello"]
  s.bindir      = "exe"
  s.executables = ["filc-hello"]
end
SPEC
  cd "$tmp"
  HOME="$tmp" gem build filc_hello.gemspec >/dev/null
  HOME="$tmp" gem install --local --no-document filc_hello-0.1.0.gem >/dev/null
  test -x /usr/local/bundle/bin/filc-hello
  filc-hello
' 2>&1)"
echo "$GEM_OUT"
printf '%s\n' "$GEM_OUT" | grep -Fxq "FILC_LOCAL_GEM_OK"

# 5. Drop-in acceptance test (downstream Dockerfile swapping only FROM)
TMP_CTX="$(mktemp -d)"
DROPIN_TAG="filc-ruby-dropin-test:${RUBY_SERIES}-${VARIANT}-$$"
cleanup_dropin() {
  docker rmi -f "$DROPIN_TAG" >/dev/null 2>&1 || true
  rm -rf "$TMP_CTX"
}
trap cleanup_dropin EXIT

cat > "${TMP_CTX}/Gemfile" <<'EOF'
# frozen_string_literal: true
source "https://rubygems.org"
EOF
cat > "${TMP_CTX}/app.rb" <<'EOF'
require "json"
require "openssl"
require "yaml"

puts JSON.generate({
  "ruby_version" => RUBY_VERSION,
  "gem_home" => ENV["GEM_HOME"],
  "bundle_app_config" => ENV["BUNDLE_APP_CONFIG"],
  "app_dot_bundle_exists" => File.exist?("/usr/src/app/.bundle"),
  "bundle_config_exists" => File.exist?("/usr/local/bundle/config"),
  "sha256" => OpenSSL::Digest::SHA256.hexdigest("hello\n"),
})
EOF
cat > "${TMP_CTX}/Dockerfile" <<EOF
FROM ${IMAGE}
WORKDIR /usr/src/app
COPY Gemfile /usr/src/app/Gemfile
RUN bundle config set --local without "development test"
COPY app.rb /usr/src/app/app.rb
CMD ["ruby", "/usr/src/app/app.rb"]
EOF

docker build -q -t "$DROPIN_TAG" "$TMP_CTX" >/dev/null
DROPIN_OUT="$(docker run --rm "$DROPIN_TAG" 2>&1)"
echo "Drop-in app output: ${DROPIN_OUT}"
printf '%s\n' "$DROPIN_OUT" | grep -Fq "\"ruby_version\":\"${RUBY_SERIES}."
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"gem_home":"/usr/local/bundle"'
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"bundle_app_config":"/usr/local/bundle"'
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"app_dot_bundle_exists":false'
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"bundle_config_exists":true'
printf '%s\n' "$DROPIN_OUT" | grep -Fq '"sha256":"5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"'

# Verify bundled toolchain & port licenses inside the image
docker run --rm --entrypoint /bin/sh "$IMAGE" -ceu '
  root="/opt/filc/${FILC_CHANNEL}"
  test -s "${root}/NOTICE"
  test -s "${root}/IMAGE-LICENSES.txt"
  test -d "${root}/LICENSES"
  ruby_port="ruby"
  if [ "${RUBY_SERIES}" != "3.3" ]; then
    ruby_port="ruby${RUBY_SERIES}"
  fi
  test -s "${root}/pizfix/share/licenses/${ruby_port}/PACKAGE-NOTICE.txt"
  count=0
  for d in "${root}/pizfix/share/licenses"/*; do
    [ -d "$d" ] || continue
    test -s "$d/PACKAGE-NOTICE.txt"
    up=0
    for f in "$d"/*; do
      [ -f "$f" ] && [ "$(basename "$f")" != "PACKAGE-NOTICE.txt" ] && [ -s "$f" ] && up=$((up + 1))
    done
    test "$up" -ge 1
    count=$((count + 1))
  done
  test "$count" -ge 1
  echo "IMAGE_LICENSES_OK: count=${count}"
'

echo "SMOKE_OK: ${IMAGE}"
