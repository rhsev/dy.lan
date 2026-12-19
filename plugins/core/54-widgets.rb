# frozen_string_literal: true

# Dylan Plugin: Widgets — the inbox for board tiles.
#
#   POST|PUT /widget/<target>         store the target's state
#   DELETE   /widget/<target>         remove it
#   GET|POST /widget/<target>/clear   the same, for callers that cannot DELETE
#   GET      /widgets                 every stored state as JSON
#
# The contract is the one of Milan's inbox, see lib/widgets.rb. Dylan keeps
# its own tiles on its own disk, so a producer that does not live on a Mac
# (a script in this container, a device on the LAN) no longer depends on one.
# The board (55-stage.rb) shows these tiles together with Milan's.
#
# A push with `urgent` is also an event. It goes out once, on arrival, to
# what config/widgets.yaml names. Both are optional:
#
#   widgets:
#     urgent:
#       ticker: { agent: "mini", path: "/ticker" }   # POST, text as the body
#       ntfy:   { url: "https://ntfy.example.org", topic: "board" }
#
# Neither delays the answer to the producer, and neither can fail the push:
# the state is stored first.

require 'json'
require 'uri'
require 'net/http'

begin
  require_relative '../../lib/widgets' unless defined?(Dylan::Widgets)
rescue LoadError => e
  warn "[Widgets] store unavailable (#{e.message})"
end

class WidgetsPlugin < Dylan::Plugin
  pattern(%r{^/widgets?(/|\?|$)})
  timeout(3)
  config_file    'widgets.yaml'
  config_section 'widgets'

  TICKER_TIMEOUT = 4

  def call(host, path, request)
    clean, query = path.split('?', 2)
    verb = request.method.to_s.upcase

    case clean
    when '/widgets', '/widgets/'
      Dylan::Response.json(Dylan::Widgets.all)
    when %r{\A/widget/([^/]+)(/clear)?\z}
      target = Regexp.last_match(1)
      clear  = !Regexp.last_match(2).nil?
      return Dylan::Response.error(400, 'Invalid target') unless Dylan::Widgets.valid_target?(target)

      if clear || verb == 'DELETE'
        Dylan::Widgets.clear(target)
        Dylan::Response.text("cleared: #{target}")
      elsif %w[POST PUT].include?(verb)
        receive(target, request, query)
      else
        Dylan::Response.error(405, 'Use POST to push, DELETE or /clear to remove')
      end
    else
      Dylan::Response.error(404, 'Not found')
    end
  end

  private

  def receive(target, request, query)
    body   = request.body ? request.read.to_s : ''
    widget = Dylan::Widgets.parse(body, content_type: request.headers['content-type'].to_s, query: query)
    stored = Dylan::Widgets.store(target, widget)

    announce(stored['text']) if stored['urgent'] && !stored['text'].to_s.strip.empty?
    Dylan::Response.text("ok: #{target}")
  rescue Dylan::Widgets::InvalidPayload => e
    Dylan::Response.error(400, e.message)
  rescue SystemCallError => e
    warn "[Widgets] #{target}: #{e.message}"
    Dylan::Response.error(500, 'Storage error')
  end

  # ── Urgent fan-out ─────────────────────────────────────────────────────────

  # Each way runs on its own, after the producer has its answer. Outside a
  # reactor (a plain unit test) they simply run.
  def announce(text)
    urgent = (config || {})['urgent'] || {}
    [-> { ticker(urgent['ticker'], text) }, -> { ntfy(urgent['ntfy'], text) }].each do |way|
      Async::Task.current? ? Async { way.call } : way.call
    end
  end

  # The ticker is a menu bar program on a Mac, so the text travels through
  # that Mac's Milan. A Mac that is off loses the ticker line and nothing else.
  def ticker(cfg, text)
    return unless cfg && !cfg['agent'].to_s.empty?

    within(TICKER_TIMEOUT) { Dylan::Milan.post!(cfg['agent'], cfg['path'] || '/ticker', text) }
  rescue StandardError => e
    warn "[Widgets] ticker: #{e.message}"
  end

  def ntfy(cfg, text)
    return unless cfg && !cfg['url'].to_s.strip.empty? && !cfg['topic'].to_s.strip.empty?

    uri  = URI("#{cfg['url'].chomp('/')}/#{cfg['topic']}")
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl      = (uri.scheme == 'https')
    http.open_timeout = 4
    http.read_timeout = 4
    req = Net::HTTP::Post.new(uri.path)
    req['Content-Type'] = 'text/plain; charset=utf-8'
    req['Priority']     = 'high'
    req.body = text
    response = http.request(req)
    warn "[Widgets] ntfy: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
  rescue StandardError => e
    warn "[Widgets] ntfy: #{e.message}"
  end
end
