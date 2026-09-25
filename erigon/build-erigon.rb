#!/usr/bin/env ruby
# frozen_string_literal: true
#
# build-erigon.rb — build the latest release of erigontech/erigon from source.
#
# Replicates: resolve latest release tag -> shallow clone at that tag into
# <base>/erigon-<tag> -> `make erigon` -> verify `erigon --version`.
# Stdlib only. Does NOT install anywhere or touch any systemd service.
#
#   ruby build-erigon.rb            # build latest release into ~/tmp/erigon-<tag>
#   ruby build-erigon.rb --smoke    # ...then boot a throwaway dev chain and check RPC
#   ruby build-erigon.rb --tag v3.7.0 --base /somewhere --force
#
# Requires: git, make, gcc, go >= 1.21 (go auto-downloads the toolchain go.mod asks for).
# Note: erigon >= 3.7 has no --mine; dev mode is PoS and paced by --dev.slot-time (min 2).

require 'json'
require 'net/http'
require 'fileutils'
require 'optparse'
require 'open3'
require 'tmpdir'

REPO = 'erigontech/erigon'
# Ports deconflicted from this host's services (live eth node: 8545/9091/30974,
# polygon stack: 8645/9191/30403, prometheus: 9090).
# caplin ports matter too: dev mode embeds Caplin (CL), whose libp2p sentinel
# defaults to 0.0.0.0:4001 (udp 4000) — 4001 is occupied on this host.
SMOKE_PORTS = { http: 8799, authrpc: 8798, grpc: 9199, torrent: 42099, p2p: 30399,
                caplin_udp: 4098, caplin_tcp: 4099, beacon_api: 5599 }.freeze

def step(msg) = puts("\e[1m==> #{msg}\e[0m")
def die(msg)  = abort("\e[31mERROR: #{msg}\e[0m")

def run(*cmd, chdir: nil)
  step(cmd.join(' '))
  ok = chdir ? system(*cmd, chdir: chdir) : system(*cmd)
  ok or die("command failed: #{cmd.join(' ')}")
end

def latest_tag
  # GitHub API first; unauthenticated API is rate-limited (60/hr), so fall
  # back to git ls-remote + highest stable semver tag.
  begin
    res = Net::HTTP.get_response(URI("https://api.github.com/repos/#{REPO}/releases/latest"))
    if res.is_a?(Net::HTTPSuccess)
      tag = JSON.parse(res.body)['tag_name']
      return tag if tag&.match?(/\Av\d/)
    end
  rescue StandardError => e
    warn "GitHub API unavailable (#{e.class}), falling back to git ls-remote"
  end
  out, st = Open3.capture2('git', 'ls-remote', '--tags', '--refs', "https://github.com/#{REPO}")
  die('cannot list remote tags') unless st.success?
  tags = out.scan(%r{refs/tags/(v\d+\.\d+\.\d+)$}).flatten
  die('no stable release tags found') if tags.empty?
  tags.max_by { |t| t.delete_prefix('v').split('.').map(&:to_i) }
end

def rpc(method)
  uri = URI("http://127.0.0.1:#{SMOKE_PORTS[:http]}/")
  req = Net::HTTP::Post.new(uri, 'content-type' => 'application/json')
  req.body = { jsonrpc: '2.0', method: method, params: [], id: 1 }.to_json
  res = Net::HTTP.start(uri.hostname, uri.port, open_timeout: 2, read_timeout: 3) { |h| h.request(req) }
  JSON.parse(res.body)['result']
rescue StandardError
  nil
end

def die_with_log(msg, log)
  if File.exist?(log)
    warn "---- last lines of #{log} ----"
    warn File.readlines(log).last(25).join
    warn '----'
  end
  die(msg)
end

def smoke_test(bin)
  step('smoke test: booting throwaway dev chain (PoS dev mode, 2s slots)')
  Dir.mktmpdir('erigon-smoke') do |dir|
    log = File.join(dir, 'erigon.log')
    pid = spawn(bin, "--datadir=#{File.join(dir, 'data')}", '--chain=dev', '--dev.slot-time=2',
                '--http.addr=127.0.0.1', "--http.port=#{SMOKE_PORTS[:http]}",
                '--http.api=eth,net,web3', "--authrpc.port=#{SMOKE_PORTS[:authrpc]}",
                "--private.api.addr=127.0.0.1:#{SMOKE_PORTS[:grpc]}",
                "--torrent.port=#{SMOKE_PORTS[:torrent]}", "--port=#{SMOKE_PORTS[:p2p]}",
                '--caplin.discovery.addr=127.0.0.1',
                "--caplin.discovery.port=#{SMOKE_PORTS[:caplin_udp]}",
                "--caplin.discovery.tcpport=#{SMOKE_PORTS[:caplin_tcp]}",
                "--beacon.api.port=#{SMOKE_PORTS[:beacon_api]}",
                '--nodiscover', '--log.console.verbosity=info',
                %i[out err] => log)
    begin
      chain_id = nil
      60.times do
        die_with_log("dev node exited early", log) if Process.wait(pid, Process::WNOHANG)
        break if (chain_id = rpc('eth_chainId'))
        sleep 1
      end
      die_with_log("RPC never came up on :#{SMOKE_PORTS[:http]}", log) unless chain_id
      puts "    chainId: #{chain_id.to_i(16)}  client: #{rpc('web3_clientVersion')}"

      # Caplin's clstages loop takes ~25s to reach its first forkchoice, so
      # give the first block a generous window.
      b0 = rpc('eth_blockNumber')
      b1 = nil
      90.times do
        b1 = rpc('eth_blockNumber')
        break if b1 && b1 != b0
        sleep 1
      end
      die_with_log('block number did not advance within 90s', log) if b1.nil? || b1 == b0
      puts "    blocks advancing: #{b0.to_i(16)} -> #{b1.to_i(16)}"
      step('smoke test PASSED')
    ensure
      begin
        Process.kill('TERM', pid)
        Process.wait(pid)
      rescue Errno::ESRCH, Errno::ECHILD
      end
    end
  end
end

opts = { base: File.expand_path('~/tmp'), tag: nil, force: false, smoke: false }
OptionParser.new do |o|
  o.banner = "Usage: #{File.basename($0)} [options] — build latest #{REPO} release from source"
  o.on('--tag TAG', 'build a specific tag (default: latest release)') { |v| opts[:tag] = v }
  o.on('--base DIR', "parent dir for the checkout (default: #{opts[:base]})") { |v| opts[:base] = File.expand_path(v) }
  o.on('--force', 'wipe an existing checkout and re-clone') { opts[:force] = true }
  o.on('--smoke', 'after building, boot a dev chain and verify RPC + block production') { opts[:smoke] = true }
end.parse!

%w[git make gcc go].each { |t| die("required tool missing: #{t}") unless system("command -v #{t} >/dev/null") }

tag = opts[:tag] || latest_tag
step("building #{REPO} #{tag}")
dir = File.join(opts[:base], "erigon-#{tag}")

if Dir.exist?(dir)
  if opts[:force]
    step("removing existing #{dir} (--force)")
    FileUtils.rm_rf(dir)
  else
    have, = Open3.capture2('git', '-C', dir, 'describe', '--tags', '--always')
    die("#{dir} exists but is at '#{have.strip}', not #{tag} — use --force to re-clone") unless have.strip == tag
    step("reusing existing checkout #{dir}")
  end
end

unless Dir.exist?(dir)
  FileUtils.mkdir_p(opts[:base])
  run('git', 'clone', '--depth', '1', '--branch', tag, "https://github.com/#{REPO}", dir)
end

run('make', 'erigon', chdir: dir)

bin = File.join(dir, 'build', 'bin', 'erigon')
ver, st = Open3.capture2(bin, '--version')
die("built binary failed --version check") unless st.success?
puts "    #{ver.strip}"
die("version mismatch: expected #{tag.delete_prefix('v')} in '#{ver.strip}'") unless ver.include?(tag.delete_prefix('v'))

smoke_test(bin) if opts[:smoke]

step("DONE — binary at #{bin} (not installed anywhere)")
