#!/usr/bin/env ruby
# frozen_string_literal: true
#
# polygon-health.rb — comprehensive sync/health report for the Polygon PoS node:
#   * Bor           (execution client)  — JSON-RPC on 127.0.0.1:8645
#   * Heimdall v2   (consensus client)  — CometBFT RPC on 127.0.0.1:26657
#
# Stdlib only (no gems). Run it as your normal user:
#     ./polygon-health.rb
# The two checks that need root — the journald tail (snapshot/stage detail)
# and `du` on the mode-750 datadirs — self-escalate with sudo, prompting once
# for your password up front. Everything else runs unprivileged, so there is
# no need to run the whole script under sudo (which would also hide a
# mise-managed ruby from root's PATH). If sudo isn't available, those two
# details are simply omitted and the rest of the report still prints.
#
# Exit code: 0 = all healthy, 1 = warnings, 2 = critical.
#
# Design (so it stays easy to extend):
#   Status / Metric / SnapshotProgress   — immutable value objects
#   Theme / Renderer                      — presentation, isolated from logic
#   Http / JsonRpcClient / RestClient     — transport adapters (DRY networking)
#   Sudo                                  — escalates only the root-only commands
#   Systemd                               — systemctl / journalctl adapter
#   HealthCheck (+ Bor/Heimdall)          — Template Method: shared flow, per-client hooks
#   Report / Section                      — Composite the renderer walks

require 'net/http'
require 'json'
require 'uri'
require 'time'
require 'open3'

module PolygonHealth
  # =========================================================================
  # Value objects
  # =========================================================================

  # A severity level: comparable by rank so "the worst of N statuses" is just
  # `Status.max(...)` — no hand-rolled rank juggling scattered around.
  class Status
    include Comparable
    attr_reader :name, :rank

    def initialize(name, rank)
      @name = name
      @rank = rank
    end

    def <=>(other) = rank <=> other.rank
    def to_s = name.to_s

    INFO = new(:info, -1) # informational; never escalates a verdict
    OK   = new(:ok,    0)
    WARN = new(:warn,  1)
    CRIT = new(:crit,  2)

    def self.max(*statuses) = statuses.flatten.max
  end

  Metric = Data.define(:label, :value, :status, :important, :note) do
    def self.build(label, value, status: Status::INFO, important: false, note: nil)
      new(label: label, value: value, status: status, important: important, note: note)
    end
  end

  SnapshotProgress = Data.define(:done, :total, :data, :download, :eta) do
    def pct = total.zero? ? 0 : (100.0 * done / total).round(1)
  end

  # A journal failure signature: a human label, the regex that spots it, and the
  # severity a hit implies. The catalogue lives on each HealthCheck as data.
  LogSignature = Data.define(:label, :pattern, :status)

  # One signature's result: freshest matching line + how many times it hit, so a
  # report line can read "no usable peers x42 (latest: …)".
  LogHit = Data.define(:label, :status, :count, :sample)

  # A client's sync verdict, kept apart from its overall health so the summary
  # can say "SYNCED" even while unrelated warnings (log noise, disk) are raised.
  SyncState = Data.define(:label, :status) do
    def self.synced          = new(label: 'SYNCED', status: Status::OK)
    def self.syncing(detail) = new(label: "SYNCING (#{detail})", status: Status::WARN)
    def self.stalled(detail) = new(label: "STALLED (#{detail})", status: Status::CRIT)
    def self.unknown         = new(label: 'UNKNOWN', status: Status::CRIT)
  end

  # On-disk footprint for one datadir. `bytes` is nil when `du` was denied
  # (datadirs are mode 750, so it needs root); the filesystem figures from
  # `df` are always available and give fill% as context.
  DiskUsage = Data.define(:path, :bytes, :fs_total, :fs_used, :fs_avail) do
    # Usable capacity excludes root-reserved blocks, so used/capacity matches
    # the "Capacity" column df prints — the fill figure admins actually expect.
    def capacity   = fs_used + fs_avail
    def share_pct  = bytes && capacity.positive? ? (100.0 * bytes / capacity).round(1) : nil
    def fs_pct     = capacity.positive? ? (100.0 * fs_used / capacity).round(1) : 0.0
  end

  Config = Data.define(:bor_rpc, :heimdall_rpc, :bor_unit, :heimdall_unit,
                       :bor_datadir, :bor_ancient, :heimdall_datadir) do
    def self.from_env
      new(
        bor_rpc:          ENV.fetch('BOR_RPC',       'http://127.0.0.1:8645'),
        heimdall_rpc:     ENV.fetch('HEIMDALL_RPC',  'http://127.0.0.1:26657'),
        bor_unit:         ENV.fetch('BOR_UNIT',      'polygon-bor'),
        heimdall_unit:    ENV.fetch('HEIMDALL_UNIT', 'polygon-heimdall'),
        bor_datadir:      ENV.fetch('BOR_DATADIR',      '/var/lib/bor/data'),           # hot state (root disk)
        bor_ancient:      ENV.fetch('BOR_ANCIENT',      '/media/wd/polygon/bor-ancient'), # freezer
        heimdall_datadir: ENV.fetch('HEIMDALL_DATADIR', '/media/wd/polygon/heimdall')
      )
    end
  end

  # =========================================================================
  # Composite the renderer walks: Report ─┬─ Section ─── Metric
  # =========================================================================
  class Section
    attr_reader :title, :metrics
    attr_writer :sync

    def initialize(title)
      @title = title
      @metrics = []
    end

    def sync = @sync || SyncState.unknown

    def add(label, value, **opts)
      @metrics << Metric.build(label, value, **opts)
      self
    end

    # Healthy baseline that only escalates — INFO metrics can't drag it down.
    def status = Status.max(Status::OK, *@metrics.map(&:status))
  end

  class Report
    attr_reader :sections

    def initialize = (@sections = [])
    def add(section) = (@sections << section; self)
    def overall = Status.max(Status::OK, *@sections.map(&:status))
  end

  # =========================================================================
  # Pure formatting helpers
  # =========================================================================
  module Format
    module_function

    def hex_i(value) = value.is_a?(String) && value.start_with?('0x') ? value.to_i(16) : value.to_i

    def duration(seconds)
      s = seconds.to_i
      return "#{s}s"                    if s < 90
      return "#{(s / 60.0).round(1)}m"  if s < 5400
      "#{(s / 3600.0).round(1)}h"
    end
  end

  # =========================================================================
  # Presentation
  # =========================================================================
  class Theme
    CODES = { bold: 1, dim: 2, red: 31, green: 32, yellow: 33, cyan: 36, star: 93 }.freeze

    def self.detect = new(enabled: $stdout.tty? && ENV['NO_COLOR'].nil?)

    def initialize(enabled:) = (@enabled = enabled)

    def paint(text, *styles)
      return text.to_s if !@enabled || styles.empty?
      "\e[#{styles.map { CODES.fetch(_1) }.join(';')}m#{text}\e[0m"
    end
  end

  class Renderer
    COLOR  = { info: nil, ok: :green, warn: :yellow, crit: :red }.freeze
    BADGE  = { ok: ' HEALTHY ', warn: ' WARN ', crit: ' CRITICAL ' }.freeze
    VERDICT = {
      ok:   'All systems healthy and synced.',
      warn: 'Operational, but syncing or minor warnings — see ★ lines above.',
      crit: 'Critical issue — service down, no peers, or disk ≥80% full. See ★ lines above.'
    }.freeze
    LABEL_WIDTH = 20

    def initialize(theme, privileged: false)
      @theme = theme
      @privileged = privileged
    end

    def render(report)
      puts banner
      report.sections.each { render_section(_1) }
      render_summary(report)
    end

    private

    def banner
      stamp = @theme.paint(Time.now.strftime('%Y-%m-%d %H:%M:%S %Z'), :dim)
      out = @theme.paint("Polygon PoS node — health report  #{stamp}", :bold)
      out += "\n#{@theme.paint('  (limited privileges — datadir size / some journald detail may be omitted)', :dim)}" unless @privileged
      out
    end

    def render_section(section)
      puts
      puts rule(section.title)
      section.metrics.each { render_metric(_1) }
    end

    def render_metric(metric)
      value = colorize(metric.value.to_s, metric.status)
      line =
        if metric.important
          star  = @theme.paint('★', :star)
          label = @theme.paint(metric.label.ljust(LABEL_WIDTH), :bold)
          "  #{star} #{label} #{@theme.paint(value, :bold)}"
        else
          "      #{metric.label.ljust(LABEL_WIDTH)} #{value}"
        end
      line += "  #{@theme.paint(metric.note, :dim)}" if metric.note
      puts line
    end

    def render_summary(report)
      puts
      puts rule('SUMMARY')
      report.sections.each do |section|
        name = section.title.split('—').first.strip.ljust(14)
        sync = @theme.paint(section.sync.label.ljust(28), color(section.sync.status), :bold)
        puts "  #{name}: sync #{sync} health #{badge(section.status)}"
      end
      puts
      puts "  Overall: #{@theme.paint(VERDICT.fetch(report.overall.name, '?'), color(report.overall), :bold)}"
      puts
    end

    def rule(title)
      dashes = '─' * [0, 58 - title.length].max
      @theme.paint("── #{title} #{dashes}", :cyan, :bold)
    end

    def badge(status) = @theme.paint(BADGE.fetch(status.name, ' UNKNOWN '), color(status), :bold)

    def colorize(text, status)
      tint = color(status)
      tint ? @theme.paint(text, tint) : text
    end

    def color(status) = COLOR.fetch(status.name, nil)
  end

  # =========================================================================
  # Transport adapters
  # =========================================================================
  class Http
    TIMEOUTS = { open_timeout: 4, read_timeout: 8 }.freeze

    def get_json(url) = JSON.parse(send_request(url, Net::HTTP::Get.new(URI(url))).body)

    def rpc(url, method, params)
      request = Net::HTTP::Post.new(URI(url), 'Content-Type' => 'application/json')
      request.body = { jsonrpc: '2.0', id: 1, method: method, params: params }.to_json
      body = JSON.parse(send_request(url, request).body)
      raise(body.dig('error', 'message') || 'rpc error') if body['error']
      body['result'] # may legitimately be false/nil
    end

    private

    def send_request(url, request)
      uri = URI(url)
      Net::HTTP.start(uri.hostname, uri.port, **TIMEOUTS) { |http| http.request(request) }
    end
  end

  # Endpoint-bound facades so call sites read as @rpc.call(...) / @rest.get(...)
  class JsonRpcClient
    def initialize(url, http)
      @url = url
      @http = http
    end

    def call(method, *params) = @http.rpc(@url, method, params)
  end

  class RestClient
    def initialize(base, http)
      @base = base
      @http = http
    end

    def get(path) = @http.get_json("#{@base}#{path}")
  end

  # Escalates ONLY the handful of commands that genuinely need root (the
  # journald read and `du` on the mode-750 datadirs). The script itself runs
  # as the normal user, so a mise-managed ruby stays on PATH — running the
  # whole thing under sudo would reset PATH to root's secure_path and the
  # `#!/usr/bin/env ruby` shebang would fail to find ruby.
  #
  # sudo's credential cache is primed once, up front, with a single interactive
  # prompt. The privileged commands are later captured via Open3 (whose stdin is
  # closed), so they can't answer a password prompt themselves — instead they
  # use `sudo -n`, which succeeds against the cached credentials.
  class Sudo
    def initialize
      @root      = Process.uid.zero?
      @available = @root ? false : ensure_credentials
    end

    # True when privileged detail is obtainable (already root, or sudo primed).
    def privileged? = @root || @available

    # Prefix a command with `sudo -n` when escalation is needed and possible;
    # otherwise return it unchanged (already root, or no sudo → degrade).
    def wrap(*command)
      return command if @root || !@available
      ['sudo', '-n', *command]
    end

    private

    # Returns true once we can run `sudo -n` without a prompt. If credentials
    # are already cached (or passwordless sudo is configured) that's immediate;
    # otherwise, when attached to a terminal, prompt once with `sudo -v`. With
    # no tty (or on refusal / no sudo) return false so callers degrade to the
    # unprivileged view rather than hanging or erroring.
    def ensure_credentials
      return true if system('sudo', '-n', 'true', out: File::NULL, err: File::NULL)
      return false unless $stdin.tty?
      warn 'Requesting sudo access for journald / disk-usage detail...'
      system('sudo', '-v')
    end
  end

  class Systemd
    State = Data.define(:active, :uptime, :started_at)

    def initialize(sudo) = (@sudo = sudo)

    def service(unit)
      active  = capture('systemctl', 'is-active', unit).strip
      stamp   = capture('systemctl', 'show', unit, '-p', 'ActiveEnterTimestamp', '--value').strip
      started = parse_time(stamp)
      State.new(active: active, started_at: started,
                uptime: started && (Time.now - started))
    rescue StandardError
      State.new(active: 'unknown', uptime: nil, started_at: nil)
    end

    # Scoped to `since` (the current service invocation) when given, so a stall
    # or panic from a PREVIOUS run still sitting in the journal can't raise a
    # stale alarm. -n caps the volume for long-lived services.
    def journal(unit, lines:, since: nil)
      cmd = ['journalctl', '-u', unit, '--no-pager', '-n', lines.to_s]
      cmd += ['--since', since.getlocal.strftime('%Y-%m-%d %H:%M:%S')] if since
      out, _err, status = Open3.capture3(*@sudo.wrap(*cmd))
      status.success? ? out : nil
    end

    private

    def capture(*command) = Open3.capture2e(*command).first

    def parse_time(stamp)
      stamp.empty? ? nil : Time.parse(stamp)
    rescue ArgumentError
      nil
    end
  end

  # Analyses a block of journal text. Kept apart from transport so the failure
  # catalogue reads as data. `scan` collapses each signature to its freshest hit
  # plus a count; `count` tallies error-level lines; `last_line_age` spots a
  # process that is still "active" but has stopped logging (wedged).
  class LogScan
    TS = /^\w{3}\s+\d+\s+\d{2}:\d{2}:\d{2}/ # journald default stamp: "Jul 02 20:06:15"

    def initialize(text) = (@lines = text.to_s.lines)

    def scan(signatures)
      signatures.filter_map do |sig|
        hits = @lines.select { |line| sig.pattern.match?(line) }
        next if hits.empty?
        LogHit.new(label: sig.label, status: sig.status,
                   count: hits.size, sample: hits.last.strip)
      end
    end

    def count(pattern, excluding: nil)
      @lines.count { |line| pattern.match?(line) && !excluding&.match?(line) }
    end

    # Raw lines matching a predicate — used for temporal checks like the
    # OtterSync stall that a single regex can't express.
    def select(&block) = @lines.select(&block)

    # Seconds since the newest timestamped line, or nil if none parses.
    def last_line_age
      stamp = @lines.reverse.find { |line| line.match?(TS) }&.slice(TS)
      stamp ? Time.now - Time.parse(stamp) : nil
    rescue ArgumentError
      nil
    end
  end

  # Measures a datadir's footprint. `du -sx -B1` reports ACTUAL on-disk blocks
  # (not `--apparent-size` — erigon's mdbx.dat is sparse and apparent size wildly
  # overcounts). `du` needs root here; `df -PB1` never does, so fs figures always
  # populate even when the per-service size is denied.
  class Disk
    UNITS = %w[B KiB MiB GiB TiB PiB].freeze

    def initialize(sudo) = (@sudo = sudo)

    def usage(path)
      total, used, avail = df(path)
      DiskUsage.new(path: path, bytes: du(path),
                    fs_total: total, fs_used: used, fs_avail: avail)
    end

    def self.humanize(bytes)
      return 'n/a' if bytes.nil?
      size = bytes.to_f
      unit = 0
      unit += 1 while size >= 1024 && unit < UNITS.size - 1 && (size /= 1024)
      unit.zero? ? "#{bytes} B" : format('%.2f %s', size, UNITS[unit])
    end

    private

    def du(path)
      out, _err, status = Open3.capture3(*@sudo.wrap('du', '-sx', '-B1', path))
      status.success? ? out[/^\s*(\d+)/, 1]&.to_i : nil
    rescue StandardError
      nil
    end

    # The leaf datadirs are mode 750, so `df` can't even stat them; walk up to
    # the first ancestor it can read. We stop at the first success, which stays
    # on the datadir's own filesystem (its mount point is an ancestor).
    def df(path)
      ancestors(path).each do |candidate|
        out, _err, status = Open3.capture3('df', '-PB1', candidate)
        next unless status.success?
        fields = out.lines.last.split
        return [fields[1].to_i, fields[2].to_i, fields[3].to_i]
      end
      [0, 0, 0]
    rescue StandardError
      [0, 0, 0]
    end

    def ancestors(path)
      result = []
      current = File.expand_path(path)
      loop do
        result << current
        parent = File.dirname(current)
        break if parent == current
        current = parent
      end
      result
    end
  end

  # =========================================================================
  # Template Method: shared check flow; subclasses fill the hooks
  # =========================================================================
  class HealthCheck
    DISK_WARN = 80 # percent — turns the figure red at or above this

    def initialize(config:, http:, systemd:, disk:)
      @config = config
      @http = http
      @systemd = systemd
      @disk = disk
    end

    # Template: every check reports its service line, then (if reachable) its
    # own metrics, then its disk footprint. Disk is added AFTER the reachable
    # block so it shows even when the RPC endpoint is down.
    def section
      @section = Section.new(title)
      add_service_state
      catch(:unreachable) { collect }
      add_log_health   # journal analysis — runs even when RPC is unreachable
      datadirs.each { add_disk_usage(_1) }
      @section
    end

    private

    # --- hooks subclasses must implement -----------------------------------
    def title        = raise(NotImplementedError)
    def service_unit = raise(NotImplementedError)
    def collect      = raise(NotImplementedError)
    def datadirs     = raise(NotImplementedError) # one disk-usage line each

    # --- log-scan hooks (safe defaults; a client overrides only what differs) --
    def log_signatures       = []                # curated LogSignature catalogue
    def error_pattern        = /\bERROR\b/i      # what counts as an error-level line
    def benign_pattern       = nil               # error lines to ignore in the tally (known noise)
    def error_warn_threshold = 1                 # this many error lines ⇒ WARN
    def log_findings(scan)   = scan.scan(log_signatures) # subclasses may add more

    # --- shared building blocks --------------------------------------------
    def add(label, value, **opts) = @section.add(label, value, **opts)

    # Memoised so add_service_state and the journal scoping share one lookup.
    def service_state = @service_state ||= @systemd.service(service_unit)

    def add_service_state
      svc = service_state
      add('systemd service', svc.active,
          status: svc.active == 'active' ? Status::OK : Status::CRIT,
          important: true,
          note: svc.uptime && "up #{Format.duration(svc.uptime)}")
    end

    # Absolute footprint (red when over 80% of the disk) plus filesystem fill%
    # as context (also red over 80%). Metric status is the worse of the two.
    def add_disk_usage(datadir)
      u = @disk.usage(datadir)
      share = u.share_pct
      size  = Disk.humanize(u.bytes)
      value = share ? "#{size} (#{share}% of disk)" : "#{size} (size needs root)"
      status = Status.max(threshold(share), threshold(u.fs_pct))
      add('disk usage', value, status: status, important: true,
          note: "filesystem #{u.fs_pct}% full, #{Disk.humanize(u.fs_avail)} free  #{u.path}")
    end

    # Red once a percentage goes over the ceiling; nil percentages don't escalate.
    def threshold(pct) = pct && pct > DISK_WARN ? Status::CRIT : Status::OK

    STALE_LOG = 600 # seconds with no log line ⇒ process likely wedged

    # Reads the service journal once (memoised) so the sync-phase and log-health
    # checks share a single journalctl call. nil when journald is unreadable
    # (no root / no sudo primed) — callers then degrade gracefully.
    def journal
      return @journal if defined?(@journal)
      @journal = @systemd.journal(service_unit, lines: 800, since: service_state.started_at)
    end

    # The safety net for trouble that never surfaces over RPC: a stalled
    # downloader, a panic, an unresolved snapshot host, or a process that is
    # "active" yet silent. This is precisely what the pure-RPC checks missed
    # during the 68h OtterSync stall (all INFO-level lines, RPC still answering).
    def add_log_health
      log = journal or
        return add('log scan', 'unavailable (needs root for journald)', status: Status::INFO)

      scan     = LogScan.new(log)
      findings = log_findings(scan)
      errors   = scan.count(error_pattern, excluding: benign_pattern)
      age      = scan.last_line_age

      status = Status.max(Status::OK, *findings.map(&:status),
                          (errors >= error_warn_threshold ? Status::WARN : Status::OK),
                          staleness_status(age))
      add('log scan', log_summary(findings, errors, age),
          status: status, important: status > Status::OK)
      findings.each do |f|
        add("  #{f.label}", clip(f.sample), status: f.status, note: "x#{f.count}")
      end
    end

    def log_summary(findings, errors, age)
      return 'clean (no problems in recent log)' if findings.empty? && errors.zero? && !stale?(age)
      parts = findings.map { |f| "#{f.label} x#{f.count}" }
      parts << "#{errors} error-level lines" if errors.positive?
      parts << "silent for #{Format.duration(age)}" if stale?(age)
      parts.join('; ')
    end

    def stale?(age)           = age && age > STALE_LOG
    def staleness_status(age) = stale?(age) ? Status::WARN : Status::OK
    def clip(text, max = 140) = text.length > max ? "#{text[0, max - 1]}…" : text

    def reachable(label)
      yield
    rescue StandardError => e
      add(label, "UNREACHABLE — #{e.message}", status: Status::CRIT, important: true)
      throw :unreachable
    end

    def peer_status(count, warn_below:)
      return Status::CRIT if count.zero?
      count < warn_below ? Status::WARN : Status::OK
    end
  end

  class BorCheck < HealthCheck
    CHAIN_ID   = 137
    MIN_PEERS  = 5
    FRESH_HEAD = 60  # seconds
    STALE_HEAD = 600 # seconds; an older head means block import has stopped

    private

    def title = "BOR  —  execution client  (#{@config.bor_rpc})"
    def service_unit = @config.bor_unit
    def datadirs = [@config.bor_datadir, @config.bor_ancient]

    STALL_TICKS = 5 # consecutive OtterSync ticks at 0 B/s ⇒ download is stuck

    # Bor (geth) logs "ERROR[10-28|17:32:48.644] …"; erigon logs "[EROR]".
    def error_pattern = /\b(ERROR|CRIT)\s*\[|\[EROR\]/
    def error_warn_threshold = 2

    # High-signal erigon failure signatures. The unresolved-host one is the
    # webseed-DNS death that root-caused the stall; no-usable-peers is the
    # bootnode/discv4 failure mode; the rest are hard stops.
    def log_signatures
      [
        LogSignature.new('unresolved snapshot host',
                         /could not resolve host|no such host|lookup .*: no such|name resolution/i, Status::CRIT),
        LogSignature.new('no usable peers',
                         /No GoodPeers|can.?t use any peers|no peers to download/i, Status::CRIT),
        LogSignature.new('panic / fatal',
                         /panic:|runtime error:|fatal error:/i, Status::CRIT),
        LogSignature.new('disk full',
                         /no space left on device|ENOSPC/i, Status::CRIT),
        # Bor halts block import while Heimdall is behind (the Lugano stall).
        LogSignature.new('waiting for Heimdall',
                         /Heimdall isn.?t synced|heimdall.*(not synced|unreachable)/i, Status::WARN)
      ]
    end

    # Prepend the temporal OtterSync-stall check to the pattern-based findings.
    def log_findings(scan) = [snapshot_stall(scan), *super].compact

    # The exact bug we hit: OtterSync "Syncing" ticks reporting 0 B/s for BOTH
    # webseed and peer across several consecutive samples ⇒ the download is dead
    # while the service stays "active" and RPC keeps answering. All INFO-level in
    # erigon, so only the journal reveals it. No OtterSync ticks (downloader off
    # or finished) ⇒ nil, so a healthy or --no-downloader node never false-trips.
    def snapshot_stall(scan)
      ticks = scan.select { |l| l.include?('OtterSync') && l.include?('Syncing') }.last(STALL_TICKS)
      return nil if ticks.size < STALL_TICKS || ticks.any? { |l| downloading?(l) }
      LogHit.new(label: 'OtterSync download STALLED (0 B/s, no progress)',
                 status: Status::CRIT, count: ticks.size, sample: ticks.last.strip)
    end

    def downloading?(line)
      [line[%r{webseed-download=(\S+)}, 1], line[%r{peer-download=(\S+)}, 1]]
        .compact.any? { |rate| !rate.start_with?('0B') }
    end

    def collect
      @rpc = JsonRpcClient.new(@config.bor_rpc, @http)
      add('client version', reachable('JSON-RPC') { @rpc.call('web3_clientVersion') })
      add_chain_id
      add_peers
      add_sync_phase
    end

    def add_chain_id
      id = Format.hex_i(@rpc.call('eth_chainId'))
      add('chain id', "#{id}#{' (bor-mainnet)' if id == CHAIN_ID}",
          status: id == CHAIN_ID ? Status::OK : Status::WARN)
    rescue StandardError => e
      add('chain id', "error: #{e.message}", status: Status::WARN)
    end

    def add_peers
      count = Format.hex_i(@rpc.call('net_peerCount'))
      add('peers', count, status: peer_status(count, warn_below: MIN_PEERS), important: true)
    rescue StandardError => e
      add('peers', "error: #{e.message}", status: Status::WARN, important: true)
    end

    # Three mutually-exclusive phases, checked most-specific first.
    def add_sync_phase
      block = Format.hex_i(@rpc.call('eth_blockNumber'))
      if (snap = snapshot_progress)
        report_snapshot(snap, block)
      elsif (sync = syncing_object)
        report_staged(sync, block)
      else
        report_head(block)
      end
    rescue StandardError => e
      add('sync phase', "error: #{e.message}", status: Status::WARN, important: true)
    end

    def report_snapshot(snap, block)
      @section.sync = SyncState.syncing("snapshot download #{snap.pct}%")
      add('sync phase', 'SNAPSHOT DOWNLOAD (OtterSync)', status: Status::WARN, important: true)
      add('  snapshot files', "#{snap.done}/#{snap.total}", note: "#{snap.pct}%")
      add('  snapshot data', snap.data.to_s,
          note: ["dl #{snap.download}", ("eta #{snap.eta}" if snap.eta)].compact.join('  '))
      add('current block', block, note: 'head appears after OtterSync finishes')
    end

    def report_staged(sync, block)
      current = Format.hex_i(sync['currentBlock'] || sync['current_block'] || block)
      target  = Format.hex_i(sync['highestBlock'] || sync['highest_block'] || 0)
      behind  = target > current ? target - current : nil
      @section.sync = SyncState.syncing(behind ? "#{behind} blocks behind" : 'catching up')
      add('sync phase', 'SYNCING', status: Status::WARN, important: true)
      add('current / target', "#{current} / #{target.positive? ? target : '?'}",
          note: behind && "#{behind} blocks behind")
      stage = active_stage(sync['stages'], current)
      add('active stage', stage) if stage
    end

    def report_head(block)
      age = head_age(block)
      # eth_syncing=false only means "not downloading"; a node waiting on
      # Heimdall says the same, so the head's age is the real test.
      @section.sync =
        if block.zero?                  then SyncState.syncing('initializing, block 0')
        elsif age && age <= FRESH_HEAD  then SyncState.synced
        elsif age && age <= STALE_HEAD  then SyncState.syncing("head #{Format.duration(age)} old")
        elsif age                       then SyncState.stalled("head #{Format.duration(age)} old")
        else                                 SyncState.unknown
        end
      add('sync phase', @section.sync.label, status: @section.sync.status, important: true)
      add('current block', block,
          status: block.positive? ? Status::OK : Status::WARN, important: true,
          note: age && "head age #{Format.duration(age)}")
    end

    def syncing_object
      result = @rpc.call('eth_syncing')
      result.is_a?(Hash) ? result : nil
    rescue StandardError
      nil
    end

    def active_stage(stages, current)
      return nil unless stages.is_a?(Array)
      match = stages.find { |s| s['stage_name'] && Format.hex_i(s['block_number']) == current }
      (match || stages.last)&.dig('stage_name')
    end

    def head_age(block)
      return nil if block.zero?
      head = @rpc.call('eth_getBlockByNumber', 'latest', false)
      return nil unless head && head['timestamp']
      Time.now.utc - Time.at(Format.hex_i(head['timestamp'])).utc
    rescue StandardError
      nil
    end

    # Parse the latest "[1/1 OtterSync] Syncing files=X/Y data=.. time-left=.. peer-download=.."
    def snapshot_progress
      log = journal or return nil
      ln = log.lines.reverse.find { |l| l.include?('OtterSync') && l.include?('Syncing') } or return nil
      files = ln.match(%r{\bfiles=(\d+)/(\d+)}) or return nil
      SnapshotProgress.new(
        done: files[1].to_i, total: files[2].to_i,
        data: ln[/\bdata=(\S+)/, 1],
        download: ln[/peer-download=(\S+)/, 1] || ln[/webseed-download=(\S+)/, 1],
        eta: ln[/time-left=(\S+)/, 1]
      )
    end
  end

  class HeimdallCheck < HealthCheck
    MIN_PEERS   = 3
    FRESH_BLOCK = 30  # seconds
    STALE_BLOCK = 300 # seconds

    private

    def title = "HEIMDALL v2  —  consensus client  (#{@config.heimdall_rpc})"
    def service_unit = @config.heimdall_unit
    def datadirs = [@config.heimdall_datadir]

    # Heimdall logs JSON; error/fatal ride in the "level" field. Routine noise is
    # excluded from the tally — a genuine error burst still trips the threshold:
    #   * CometBFT peer churn ("Stopping peer for error": EOF, oversized message)
    #   * late/duplicate consensus votes ("error adding vote")
    #   * "Failed to set … retain height: invalid height value" on every block
    #     while min-retain-blocks points below the pruned snapshot's first block
    def error_pattern = /"level":"(error|fatal)"/
    def benign_pattern = Regexp.union('Stopping peer for error', 'event already processed',
                                      'error adding vote', /invalid height value.*retain height/)
    def error_warn_threshold = 3

    def log_signatures
      [
        LogSignature.new('consensus failure', /CONSENSUS FAILURE/i, Status::CRIT),
        LogSignature.new('panic / fatal', /panic:|"level":"fatal"|fatal error:/i, Status::CRIT),
        LogSignature.new('app hash mismatch', /wrong .*app.?hash|app.?hash mismatch/i, Status::CRIT),
        LogSignature.new('disk full', /no space left on device|ENOSPC/i, Status::CRIT)
      ]
    end

    def collect
      @rest = RestClient.new(@config.heimdall_rpc, @http)
      status = reachable('CometBFT RPC') { @rest.get('/status').fetch('result') }
      add_identity(status['node_info'])
      add_sync(status['sync_info'])
      add_peers
    end

    def add_identity(info)
      info ||= {}
      add('moniker / network', "#{info['moniker']}  #{info['network']}".strip)
    end

    def add_sync(sync)
      catching = sync['catching_up']
      age = block_age(sync['latest_block_time'])
      # catching_up=false alone isn't enough: a node that has lost its peers
      # stops catching up yet falls behind, which only the block age reveals.
      @section.sync =
        if catching                     then SyncState.syncing('catching_up')
        elsif age.nil?                  then SyncState.unknown
        elsif age <= FRESH_BLOCK        then SyncState.synced
        elsif age <= STALE_BLOCK        then SyncState.syncing("block #{Format.duration(age)} old")
        else                                 SyncState.stalled("block #{Format.duration(age)} old")
        end
      add('sync phase', @section.sync.label, status: @section.sync.status, important: true)
      add('catching_up', catching, status: catching ? Status::WARN : Status::OK)
      add('latest height', sync['latest_block_height'],
          status: block_age_status(age), important: true,
          note: age && "block age #{Format.duration(age)}")
    end

    def add_peers
      count = @rest.get('/net_info').dig('result', 'n_peers').to_i
      add('peers', count, status: peer_status(count, warn_below: MIN_PEERS), important: true)
    rescue StandardError => e
      add('peers', "n/a (#{e.message})")
    end

    def block_age(stamp)
      Time.now.utc - Time.parse(stamp).utc
    rescue StandardError
      nil
    end

    def block_age_status(age)
      return Status::INFO if age.nil?
      return Status::OK   if age <= FRESH_BLOCK
      return Status::WARN if age <= STALE_BLOCK
      Status::CRIT
    end
  end

  # =========================================================================
  # Composition root
  # =========================================================================
  def self.run
    config  = Config.from_env
    http    = Http.new
    sudo    = Sudo.new
    systemd = Systemd.new(sudo)
    disk    = Disk.new(sudo)

    report = Report.new
    [BorCheck, HeimdallCheck].each do |klass|
      report.add(klass.new(config: config, http: http, systemd: systemd, disk: disk).section)
    end

    Renderer.new(Theme.detect, privileged: sudo.privileged?).render(report)
    report.overall.rank.clamp(0, 2)
  end
end

exit(PolygonHealth.run) if __FILE__ == $PROGRAM_NAME
