#!/usr/bin/env ruby
# frozen_string_literal: true
#
# eth-health.rb — sync/health report for the Ethereum mainnet Erigon node:
#   * Erigon  (execution layer) — JSON-RPC on 127.0.0.1:8545
#   * Caplin  (embedded consensus layer) — Beacon API on 127.0.0.1:5555
#
# Stdlib only (no gems). Run it as your normal user:
#     ./eth-health.rb
# The local head is compared against a public reference RPC (only
# eth_blockNumber is sent). Override with REF_RPC=<url>, or disable the
# comparison with REF_RPC= (empty).
#
# Exit code: 0 = all healthy, 1 = warnings, 2 = critical.
#
# Environment overrides: ERIGON_RPC, BEACON_API, ERIGON_UNIT, ERIGON_DATADIR, REF_RPC.

require 'net/http'
require 'json'
require 'uri'
require 'time'
require 'open3'

module EthHealth
  # =========================================================================
  # Value objects
  # =========================================================================

  # A severity level: comparable by rank so "the worst of N statuses" is just
  # `Status.max(...)`.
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

  # A layer's sync verdict, kept apart from its overall health so the summary
  # can say "SYNCED" even while unrelated warnings (log noise, disk) are raised.
  SyncState = Data.define(:label, :status) do
    def self.synced          = new(label: 'SYNCED', status: Status::OK)
    def self.syncing(detail) = new(label: "SYNCING (#{detail})", status: Status::WARN)
    def self.stalled(detail) = new(label: "STALLED (#{detail})", status: Status::CRIT)
    def self.unknown         = new(label: 'UNKNOWN', status: Status::CRIT)
  end

  Config = Data.define(:erigon_rpc, :beacon_api, :erigon_unit, :erigon_datadir, :ref_rpc) do
    def self.from_env
      new(
        erigon_rpc:     ENV.fetch('ERIGON_RPC',     'http://127.0.0.1:8545'),
        beacon_api:     ENV.fetch('BEACON_API',     'http://127.0.0.1:5555'),
        erigon_unit:    ENV.fetch('ERIGON_UNIT',    'erigon'),
        erigon_datadir: ENV.fetch('ERIGON_DATADIR', '/var/lib/erigon'),
        ref_rpc:        ENV.fetch('REF_RPC',        'https://ethereum-rpc.publicnode.com')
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
    def status = Status.max(Status::OK, sync.status, *@metrics.map(&:status))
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

    def num(n) = n.to_s.reverse.scan(/\d{1,3}/).join(',').reverse

    def duration(seconds)
      s = seconds.to_i
      return "#{s}s"                    if s < 90
      return "#{(s / 60.0).round(1)}m"  if s < 5400
      return "#{(s / 3600.0).round(1)}h" if s < 172_800
      "#{(s / 86_400.0).round(1)}d"
    end

    def bytes(n)
      return 'n/a' unless n
      units = %w[B KB MB GB TB PB]
      i = n.positive? ? [(Math.log(n) / Math.log(1024)).floor, units.size - 1].min : 0
      format('%.1f %s', n.to_f / (1024**i), units[i])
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
      crit: 'Critical issue — service down, stalled, no peers, or disk ≥80% full. See ★ lines above.'
    }.freeze
    LABEL_WIDTH = 20

    def initialize(theme) = (@theme = theme)

    def render(report)
      puts banner
      report.sections.each { render_section(_1) }
      render_summary(report)
    end

    private

    def banner
      stamp = @theme.paint(Time.now.strftime('%Y-%m-%d %H:%M:%S %Z'), :dim)
      @theme.paint("Ethereum mainnet node (Erigon) — health report  #{stamp}", :bold)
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
  # Transport / system adapters
  # =========================================================================
  class Http
    TIMEOUTS = { open_timeout: 4, read_timeout: 8 }.freeze

    def get_json(url) = JSON.parse(send_request(url, Net::HTTP::Get.new(URI(url))).body)

    def rpc(url, method, *params)
      request = Net::HTTP::Post.new(URI(url), 'Content-Type' => 'application/json')
      request.body = { jsonrpc: '2.0', id: 1, method: method, params: params }.to_json
      body = JSON.parse(send_request(url, request).body)
      raise(body.dig('error', 'message') || 'rpc error') if body['error']
      body['result'] # may legitimately be false/nil
    end

    private

    def send_request(url, request)
      uri = URI(url)
      Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == 'https', **TIMEOUTS) do |http|
        http.request(request)
      end
    end
  end

  module System
    module_function

    def capture(*command) = Open3.capture2e(*command).first

    # [active-state, uptime-seconds or nil, started-at Time or nil]
    def service(unit)
      active = capture('systemctl', 'is-active', unit).strip
      stamp  = capture('systemctl', 'show', unit, '-p', 'ActiveEnterTimestamp', '--value').strip
      started = stamp.empty? ? nil : Time.parse(stamp)
      [active, started && (Time.now - started), started]
    rescue StandardError
      ['unknown', nil, nil]
    end

    # Journal text since `since`, or nil if journald is unreadable for this
    # user (not in the adm / systemd-journal group). No sudo: this is detail.
    def journal(unit, since:)
      out, _err, status = Open3.capture3('journalctl', '-u', unit, '--no-pager', '-q',
                                         '--since', since.getlocal.strftime('%Y-%m-%d %H:%M:%S'))
      status.success? && !out.empty? ? out : nil
    end

    # [total, used, avail] bytes for the filesystem holding `path`. Walks up
    # the tree because the datadir itself may not be stat-able by this user.
    def df(path)
      candidate = path
      loop do
        out, _err, status = Open3.capture3('df', '-PB1', candidate)
        if status.success?
          _fs, total, used, avail = out.lines.last.split
          return [total.to_i, used.to_i, avail.to_i]
        end
        break if candidate == '/'
        candidate = File.dirname(candidate)
      end
      nil
    end
  end

  # =========================================================================
  # Checks
  # =========================================================================

  # Execution layer: Erigon's JSON-RPC, its systemd unit, journal and disk.
  class ErigonCheck
    FRESH_BLOCK = 60   # seconds — head older than this ⇒ WARN
    STALE_BLOCK = 300  # seconds — head older than this ⇒ CRIT
    LAG_WARN    = 3    # blocks behind reference ⇒ WARN
    LAG_CRIT    = 32   # blocks behind reference ⇒ CRIT
    MIN_PEERS   = 5
    DISK_WARN   = 80   # percent
    LOG_WINDOW  = 900  # seconds of journal to scan

    def initialize(config, http)
      @config = config
      @http = http
    end

    def section
      @section = Section.new('Erigon — execution layer')
      add_service
      catch(:unreachable) do
        add_client
        add_sync
        add_peers
      end
      add_journal
      add_disk
      @section
    end

    private

    def add(label, value, **opts) = @section.add(label, value, **opts)
    def rpc(method, *params) = @http.rpc(@config.erigon_rpc, method, *params)

    def add_service
      active, uptime, @started = System.service(@config.erigon_unit)
      add('systemd service', active, important: true,
          status: active == 'active' ? Status::OK : Status::CRIT,
          note: uptime && "up #{Format.duration(uptime)}")
    end

    def add_client
      add('client', rpc('web3_clientVersion'))
      add('chain id', Format.hex_i(rpc('eth_chainId')).then { _1 == 1 ? '1 (mainnet)' : _1.to_s })
    rescue StandardError => e
      add('JSON-RPC', "unreachable (#{e.message})", status: Status::CRIT, important: true,
          note: @config.erigon_rpc)
      throw :unreachable
    end

    def add_sync
      syncing = rpc('eth_syncing')
      head    = rpc('eth_getBlockByNumber', 'latest', false)
      number  = Format.hex_i(head['number'])
      age     = Time.now.to_i - Format.hex_i(head['timestamp'])
      lag     = reference_lag(number)
      # After a restart Caplin replays the missed beacon blocks before the
      # execution head moves, and eth_syncing says false throughout — so an old
      # head is only a stall if the consensus layer isn't catching up either.
      @catching_up = syncing || caplin_syncing?

      add('eth_syncing', eth_syncing_label(syncing),
          status: @catching_up ? Status::WARN : Status::OK)
      add_stages(syncing) if syncing.is_a?(Hash)
      add('head block', Format.num(number), important: true, note: head['hash'])
      add('head age', Format.duration(age), status: catching_up_cap(age_status(age)), important: true)
      add_lag(lag) unless lag.nil?

      @section.sync = verdict(syncing, age, lag)
    end

    def eth_syncing_label(syncing)
      return 'true (staged sync in progress)' if syncing
      @catching_up ? 'false (waiting for Caplin to catch up)' : 'false'
    end

    # Best effort: an unreachable Beacon API must not hide a real stall.
    def caplin_syncing?
      @http.get_json("#{@config.beacon_api}/eth/v1/node/syncing").dig('data', 'is_syncing') == true
    rescue StandardError
      false
    end

    # Being behind is expected while catching up: WARN, not CRIT.
    def catching_up_cap(status) = @catching_up ? [status, Status::WARN].min : status

    # eth_syncing in Erigon returns per-stage progress while catching up.
    def add_stages(syncing)
      target = Format.hex_i(syncing['highestBlock'])
      add('sync target', Format.num(target))
      Array(syncing['stages']).each do |stage|
        done = Format.hex_i(stage['block_number'])
        pct  = target.positive? ? (100.0 * done / target).round(1) : 0
        add("  #{stage['stage_name']}", "#{Format.num(done)} (#{pct}%)")
      end
    end

    def add_lag(lag)
      value  = lag.is_a?(Integer) ? "#{lag} block#{'s' unless lag.abs == 1} behind" : lag
      status = lag.is_a?(Integer) ? catching_up_cap(lag_status(lag)) : Status::INFO
      add('vs reference', value, status: status, important: lag.is_a?(Integer),
          note: URI(@config.ref_rpc).host)
    end

    # Integer blocks behind (negative = we're ahead), a String on failure,
    # nil when the comparison is disabled.
    def reference_lag(local)
      return nil if @config.ref_rpc.to_s.empty?
      Format.hex_i(@http.rpc(@config.ref_rpc, 'eth_blockNumber')) - local
    rescue StandardError => e
      "n/a (#{e.message})"
    end

    def verdict(syncing, age, lag)
      behind = lag.is_a?(Integer) ? lag : 0
      return SyncState.stalled("head #{Format.duration(age)} old") if age > STALE_BLOCK && !@catching_up
      return SyncState.syncing("#{Format.num(behind)} behind") if @catching_up || behind >= LAG_WARN
      return SyncState.syncing("head #{Format.duration(age)} old") if age > FRESH_BLOCK
      SyncState.synced
    end

    def add_peers
      count = Format.hex_i(rpc('net_peerCount'))
      status = if count.zero? then Status::CRIT
               elsif count < MIN_PEERS then Status::WARN
               else Status::OK
               end
      add('peers', count, status: status, important: true)
    rescue StandardError => e
      add('peers', "n/a (#{e.message})")
    end

    # Recent journal: last "head validated" (execution keeping up with the CL)
    # and an error-line tally. Scoped to the current service run.
    def add_journal
      since = [Time.now - LOG_WINDOW, @started].compact.max
      text = System.journal(@config.erigon_unit, since: since)
      return add('journal', 'unreadable (add user to systemd-journal group)') unless text

      lines  = text.lines
      errors = lines.count { _1.include?('[EROR]') || _1.include?('[CRIT]') }
      add("errors (#{Format.duration(Time.now - since)})", errors,
          status: errors.zero? ? Status::OK : Status::WARN)

      last = lines.reverse.find { _1.include?('head validated') }
      if last && (exec = last[/execution=(\S+)/, 1])
        add('last head validated', "block #{Format.num(last[/number=(\d+)/, 1])}", note: "execution=#{exec}")
      end
      mgas = last && last[/avg mgas\/s=([\d.]+)/, 1]
      add('avg throughput', "#{mgas} Mgas/s") if mgas
    end

    def add_disk
      total, used, avail = System.df(@config.erigon_datadir)
      return add('disk', 'n/a') unless total
      pct = (100.0 * used / (used + avail)).round(1)
      add('filesystem', "#{pct}% full", important: true,
          status: pct >= DISK_WARN ? Status::CRIT : Status::OK,
          note: "#{Format.bytes(avail)} free of #{Format.bytes(total)}  #{@config.erigon_datadir}")
    end

    def age_status(age)
      return Status::OK   if age <= FRESH_BLOCK
      return Status::WARN if age <= STALE_BLOCK
      Status::CRIT
    end

    def lag_status(lag)
      return Status::OK   if lag < LAG_WARN
      return Status::WARN if lag < LAG_CRIT
      Status::CRIT
    end
  end

  # Consensus layer: Caplin, embedded in the Erigon process, via the Beacon API.
  class CaplinCheck
    MIN_PEERS = 20
    SLOT_SECONDS = 12
    GENESIS = 1_606_824_023 # mainnet beacon genesis time
    LOG_WINDOW = 900 # seconds of journal searched for the Forward Sync line

    ForwardSync = Data.define(:slot, :distance, :eta, :age) # age: seconds since it was logged

    def initialize(config, http)
      @config = config
      @http = http
    end

    def section
      @section = Section.new('Caplin — consensus layer')
      add_sync
      add_peers
      add_finality
      @section
    rescue StandardError => e
      @section.add('Beacon API', "unreachable (#{e.message})", status: Status::CRIT, important: true,
                   note: @config.beacon_api)
      @section
    end

    private

    def get(path) = @http.get_json("#{@config.beacon_api}#{path}").fetch('data')
    def add(label, value, **opts) = @section.add(label, value, **opts)

    def add_sync
      s = get('/eth/v1/node/syncing')
      head     = s['head_slot'].to_i
      distance = s['sync_distance'].to_i
      wall     = (Time.now.to_i - GENESIS) / SLOT_SECONDS
      # During the post-restart forward sync the API reports head_slot 0 (so a
      # "distance" of every slot since genesis); the journal has the real figure.
      forward  = forward_sync if s['is_syncing'] && head.zero?
      return add_forward_sync(forward, wall) if forward

      add('is_syncing', s['is_syncing'], status: s['is_syncing'] ? Status::WARN : Status::OK)
      add('head slot', Format.num(head), important: true, note: "wall-clock slot #{Format.num(wall)}")
      add('sync distance', distance, important: true,
          status: distance <= 2 ? Status::OK : Status::WARN)
      add('optimistic', s['is_optimistic'], status: s['is_optimistic'] ? Status::WARN : Status::OK)
      add('EL offline', s['el_offline'], status: s['el_offline'] ? Status::CRIT : Status::OK) if s.key?('el_offline')

      @section.sync =
        if s['is_syncing'] || distance > 2 then SyncState.syncing("#{Format.num(distance)} slots behind")
        elsif s['is_optimistic'] then SyncState.syncing('optimistic')
        else SyncState.synced
        end
    end

    def add_forward_sync(forward, wall)
      add('is_syncing', 'true (forward sync after restart)', status: Status::WARN)
      add('head slot', Format.num(forward.slot), important: true,
          note: "wall-clock slot #{Format.num(wall)}  (from journal; API reports 0 until done)")
      add('sync distance', "#{Format.num(wall - forward.slot)} slots", status: Status::WARN, important: true,
          note: "#{forward.distance} of chain time, eta #{forward.eta}#{forward_age_note(forward)}")
      @section.sync = SyncState.syncing("#{forward.distance} behind")
    end

    # Caplin stops logging the line once it hands over to block execution, so say how old it is.
    def forward_age_note(forward) = forward.age ? "  (logged #{Format.duration(forward.age)} ago)" : ''

    # Latest "[Caplin] Forward Sync … progress=<slot> distance-from-chain-tip=… estimated-time-remaining=…"
    # line of the current service run, or nil (journal unreadable / none logged).
    def forward_sync
      _active, _uptime, started = System.service(@config.erigon_unit)
      text = System.journal(@config.erigon_unit, since: [Time.now - LOG_WINDOW, started].compact.max) or return nil
      line = text.lines.reverse.find { _1.include?('Forward Sync') && _1.include?('progress=') } or return nil
      ForwardSync.new(slot: line[/progress=(\d+)/, 1].to_i,
                      distance: line[/distance-from-chain-tip=(\S+)/, 1] || '?',
                      eta: line[/estimated-time-remaining=(\S+)/, 1] || '?',
                      age: (Time.now - Time.parse(line[0, 15]) rescue nil))
    end

    def add_peers
      count = get('/eth/v1/node/peer_count')['connected'].to_i
      status = if count.zero? then Status::CRIT
               elsif count < MIN_PEERS then Status::WARN
               else Status::OK
               end
      add('peers', count, status: status, important: true)
    rescue StandardError => e
      add('peers', "n/a (#{e.message})")
    end

    # Finalized epoch should trail the current epoch by ~2; more means the
    # node (or the network) isn't finalizing.
    def add_finality
      cp = get('/eth/v1/beacon/states/head/finality_checkpoints')
      finalized = cp.dig('finalized', 'epoch').to_i
      current   = (Time.now.to_i - GENESIS) / SLOT_SECONDS / 32
      gap = current - finalized
      add('finalized epoch', Format.num(finalized),
          status: gap <= 3 ? Status::OK : Status::WARN,
          note: "#{gap} epochs behind current (#{Format.num(current)})")
    rescue StandardError => e
      add('finalized epoch', "n/a (#{e.message})")
    end
  end

  # =========================================================================
  # Composition root
  # =========================================================================
  def self.run
    config = Config.from_env
    http   = Http.new

    report = Report.new
    [ErigonCheck, CaplinCheck].each { report.add(_1.new(config, http).section) }

    Renderer.new(Theme.detect).render(report)
    report.overall.rank.clamp(0, 2)
  end
end

exit(EthHealth.run) if __FILE__ == $PROGRAM_NAME
