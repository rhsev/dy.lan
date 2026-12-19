# frozen_string_literal: true

# Dylan Plugin: Stage (multi-instance)
# Browser-based control panel (Stream Deck style) for Milan actions,
# live script streaming, cheat sheets, and background job monitoring.
#
# **Architecture**: StageBase is the abstract class holding all logic.
# Concrete instances are defined as small subclasses below — each with its own
# URL prefix and config file. A fix in the base propagates to all instances.
#
# Routes pro Instance (z.B. mit Prefix /stage):
#   GET /stage              → Dashboard (default-Panel serverseitig aktiv)
#   GET /stage/panel/<id>   → Panel-Fragment (mit X-Requested-With: fetch) oder
#                              volle Seite mit diesem Panel aktiv (Direktaufruf)
#   GET /stage/assets/<f>   → CSS/JS-Assets (gecacht, shared zwischen Instanzen)
#   GET /stage/sheet/<id>   → Cheat sheet fragment (legacy)
#   GET /stage/run/<id>     → SSE stream proxy
#   GET /stage/notes/...    → Notes-Source via Milan
#   GET /stage/album/<b>    → Album-Seite via Milan (iframe-Dokument)
#   GET /stage/config.json  → buttons, links and Milan agents as JSON
#   GET /stage/board.json   → the widget board as JSON (both inboxes merged)
#
# Panel-Renderer (type: panel, panel: links|widget|jobs|notes) rendern
# serverseitig. action/stream/input bleiben JS-getrieben — sie sind keine
# Panels, sondern Aktionen mit Ausgabe.

require 'yaml'
require 'cgi'
require 'json'
require 'uri'
require 'time'    # Time.parse in render_jobs_fragment
require 'digest'  # ETag over the widget states

# The ANSI renderer lives in lib/ and is normally loaded by server.rb. A
# deployment that mounts only plugins/ runs the image's server.rb instead —
# then the plugin fetches it itself. If lib/ is missing there too, tiles lose
# their colour rather than taking the whole Stage down with them.
begin
  require_relative '../../lib/ansi' unless defined?(Dylan::Ansi)
rescue LoadError => e
  warn "[Stage] ANSI renderer unavailable (#{e.message}) — tiles render uncoloured"
end

# Same for the widget store: without it the board shows Milan's tiles only.
begin
  require_relative '../../lib/widgets' unless defined?(Dylan::Widgets)
rescue LoadError => e
  warn "[Stage] widget store unavailable (#{e.message}) — the board shows Milan's tiles only"
end

# ── Abstrakte Basis ──────────────────────────────────────────────────────────

class StageBase < Dylan::Plugin
  abstract     # do not route directly — base class only
  timeout(5.0)

  SHEETS_DIR = File.join(__dir__, '..', '..', 'data', 'cheatsheet')
  ASSETS_DIR = File.join(__dir__, 'stage')
  ASSET_TYPES = {
    'style.css'                    => 'text/css; charset=UTF-8',
    'app.js'                       => 'application/javascript; charset=UTF-8',
    'MonaspaceArgon-Variable.woff2'   => 'font/woff2'
  }.freeze

  class << self
    # URL prefix for this instance (e.g. '/stage'). Set by subclasses.
    def url_prefix(prefix = nil)
      @url_prefix = prefix if prefix
      @url_prefix
    end
  end

  def initialize
    super
    @assets = Dylan::StaticAssets.new(dir: ASSETS_DIR, types: ASSET_TYPES)
  end

  def call(host, path, request)
    config        # hot-reload if needed (mtime check is throttled)
    clean = path.split('?').first
    # Strip prefix so all subsequent regexes are instance-independent
    remainder = clean.sub(/\A#{Regexp.escape(self.class.url_prefix)}/, '')

    case remainder
    when %r{^/assets/icons/([\w-]+\.svg)$}
      serve_icon(Regexp.last_match(1))
    when %r{^/assets/([\w.-]+)$}
      @assets.serve(Regexp.last_match(1), request)
    when %r{^/notes/([^/]+)/assets/(.+)$}
      handle_note_asset(Regexp.last_match(1), Regexp.last_match(2))
    when %r{^/notes/([^/]+)/(.+)$}
      handle_note_render(Regexp.last_match(1), Regexp.last_match(2))
    when %r{^/notes/([^/]+)/?$}
      handle_note_list(Regexp.last_match(1))
    when %r{^/sheet/(.+)$}
      # Legacy: kept for backwards compat, route to default notes source
      handle_note_render(default_notes_source, CGI.unescape(Regexp.last_match(1)))
    when %r{^/run/(.+)$}
      handle_stream_run(Regexp.last_match(1))
    when %r{^/panel/([\w-]+)$}
      id = Regexp.last_match(1)
      fetch_request?(request) ? handle_panel(id, request, host) : handle_index(id)
    when %r{^/album(?:/(.*))?$}
      handle_album_frame(Regexp.last_match(1).to_s)
    when '/jobs/check'
      # Moved to its own plugin (60-jobs.rb). Said out loud: without this the
      # old URL would fall through to the index page, and a cron line still
      # pointing here would succeed every minute while doing nothing.
      Dylan::Response.error(410, 'Moved: the job check is now GET /jobs/check')
    when '/agents/status'
      Dylan::Response.json(Dylan::Milan.health_check)
    when '/config.json'
      handle_config_json(request)
    when '/board.json'
      handle_board_json(request)
    else
      handle_index
    end
  end

  private

  # ── Handlers ───────────────────────────────────────────────────────────────

  def handle_index(active_panel_id = nil)
    html = render_html(active_panel_id)
    return Dylan::Response.html(html) unless active_panel_id

    # Same URL, two answers: /panel/<id> is a fragment for a fetch and the
    # whole page for a plain navigation. A cache that is not told about the
    # header would eventually hand one out in place of the other.
    Async::HTTP::Protocol::Response[200,
      { 'content-type' => 'text/html; charset=UTF-8',
        'vary'         => VARY_FETCH },
      Protocol::HTTP::Body::Buffered.wrap(html)]
  end

  VARY_FETCH = 'x-requested-with'

  def fetch_request?(request)
    Array(request.headers['x-requested-with']).flatten.join(',').include?('fetch')
  end

  # ── Panels (type: panel) ─────────────────────────────────────────────────
  #
  # One fragment endpoint for every panel button. The button's `panel` field
  # picks the renderer — a new panel kind is a case branch here, not a second
  # route. `/panel/<id>` always answers with the fragment; a plain browser
  # navigation (no X-Requested-With) gets the full page instead, with the
  # panel wired up as the active button — see handle_index/render_html.
  def handle_panel(id, request, host = nil)
    btn = all_buttons.find { |b| b['id'] == id && b['type'] == 'panel' }
    return Dylan::Response.error(404, "Panel '#{CGI.escape_html(id)}' not found") unless btn

    response = case btn['panel']
               when 'links'  then conditional_html(request, links_etag(btn)) { render_link_grid(btn['source'], host) }
               when 'widget' then handle_widgets(request, host)
               when 'jobs'   then handle_jobs_view
               when 'notes'  then render_notes_panel(btn['source'] || btn['id'])
               when 'frame'  then render_frame_panel(btn['src'].to_s)
               when 'album'  then render_album_panel(btn['source'].to_s)
               else Dylan::Response.error(404, "Panel '#{CGI.escape_html(id)}' not found")
               end

    response.headers['vary'] = VARY_FETCH unless response.headers['vary']
    response
  end

  # Links change only with the YAML — config_mtime is the whole input, unlike
  # the widget board's ETag which has to reflect live pushed state.
  def links_etag(btn)
    %("#{Digest::SHA256.hexdigest("links:#{btn['source']}:#{config_mtime.to_i}")[0, 16]}")
  end

  # Shared 304-or-render flow for ETag'd HTML fragments. The 304 repeats the
  # Vary header — a validated cache entry has to keep the same key it was
  # stored under.
  def conditional_html(request, etag)
    inm = Array(request.headers['if-none-match']).flatten.join(',')
    if !inm.empty? && (inm == '*' || inm.include?(etag))
      return Async::HTTP::Protocol::Response[304, { 'etag' => etag, 'vary' => VARY_FETCH }, []]
    end

    html = Protocol::HTTP::Body::Buffered.wrap(yield)
    Async::HTTP::Protocol::Response[200,
      { 'content-type'  => 'text/html; charset=UTF-8',
        'etag'          => etag,
        'vary'          => VARY_FETCH,
        'cache-control' => 'no-cache' },
      html]
  end

  # The stage's home view: the `default: true` panel button, if any. A stage
  # without one (e.g. /manage) keeps the plain "Button wählen" placeholder.
  def default_panel
    all_buttons.find { |b| b['type'] == 'panel' && b['default'] }
  end

  # URL-encoding note: source_id and filename arrive already URL-encoded from
  # the browser (encodeURIComponent). We forward them to Milan as-is — re-encoding
  # would turn "%20" into "%2520" and make files with spaces unreachable.

  def handle_note_list(source_id)
    Dylan::Milan.rescued(notes_agent, label: 'Notes') do
      response = Dylan::Milan.get!(notes_agent, "/notes/#{source_id}")
      Dylan::Response.json(JSON.parse(response.body.empty? ? '[]' : response.body))
    end
  end

  def handle_note_render(source_id, filename)
    Dylan::Milan.rescued(notes_agent, label: 'Notes') do
      name = File.basename(filename)  # blockt Path-Traversal in der Datei-Komponente
      response = Dylan::Milan.get!(notes_agent, "/notes/#{source_id}/#{name}")

      # Rewrite relative asset paths so browser fetches via Dylan (instance-aware)
      prefix = self.class.url_prefix
      html = response.body.gsub(/\b(src|href)="((images|css)\/[^"]+)"/) do
        "#{$1}=\"#{prefix}/notes/#{source_id}/assets/#{$2}\""
      end

      Dylan::Response.html(html)
    end
  end

  def handle_note_asset(source_id, asset_path)
    Dylan::Milan.rescued(notes_agent, label: 'Notes') do
      response = Dylan::Milan.get!(notes_agent, "/notes/#{source_id}/assets/#{asset_path}")
      ct   = response.headers['content-type'] || 'application/octet-stream'
      body = Protocol::HTTP::Body::Buffered.wrap(response.body)
      Async::HTTP::Protocol::Response[200, { 'content-type' => ct }, body]
    end
  end

  # Notes panel: file list + empty content pane in one fragment. The list
  # click still fetches /notes/<source>/<file> as before — only the initial
  # scaffold moved server-side, so a fresh panel load is one request instead
  # of "list, then render" over two.
  def render_notes_panel(source_id)
    Dylan::Milan.rescued(notes_agent, label: 'Notes') do
      response = Dylan::Milan.get!(notes_agent, "/notes/#{source_id}")
      files    = JSON.parse(response.body.empty? ? '[]' : response.body)
      Dylan::Response.html(notes_panel_html(files, source_id))
    end
  end

  # Frame panel: any page of this dylan, embedded and CSS-isolated in an iframe
  # that fills the pad. `src` is a path on the same host, e.g. "/monitor". The
  # panel handler returns at once; the page loads as its own request.
  def render_frame_panel(src)
    return Dylan::Response.error(404, 'Frame panel needs src: a path starting with /') unless src.start_with?('/') && !src.start_with?('//')
    Dylan::Response.html(%(<iframe class="cb-panel" src="#{CGI.escape_html(src)}"></iframe>))
  end

  # Albums panel: an iframe on the
  # stage's own /album/ route, so the album keeps its own stylesheet instead of
  # being spliced into the pad's document. `source` names the album to open
  # first; without it milan picks the first one it has rendered. The album page
  # brings its own chip row over the other albums.
  def render_album_panel(binder)
    src = "#{self.class.url_prefix}/album/#{binder}"
    Dylan::Response.html(%(<iframe class="cb-panel" src="#{CGI.escape_html(src)}"></iframe>))
  end

  # The iframe's own document: the album page from milan's album script. Its
  # image paths point at milan's /notes/... route; they have to travel through
  # this stage instance, which is the only thing here that can reach milan.
  def handle_album_frame(binder)
    stream_milan_page("/album/#{binder}", label: 'Album')
  end

  # The album route proxies a *script run*, not a lookup: album-kit draws an
  # album the first time it is opened, which can outlast the stage's budget.
  # Response.deferred returns at once and fetches afterwards; a failure then
  # arrives as a readable page inside the frame, where a 502 would render as a
  # blank panel.
  def stream_milan_page(path, label:)
    prefix = self.class.url_prefix
    failed = lambda do |e|
      # milan answered with an error of its own (script missing, render
      # failed), or could not be reached at all.
      answered = e.is_a?(Dylan::Milan::ErrorResponse)
      frame_error_html(label, answered ? e.body.strip : e.message, reached: answered)
    end

    Dylan::Response.deferred(on_error: failed) do
      Dylan::Milan.prefix_notes_links(Dylan::Milan.get!(notes_agent, path).body, prefix)
    end
  end

  # Readable inside the panel, in the panel's own colours, and without a
  # stylesheet request that would have to succeed first.
  def frame_error_html(label, message, reached: false)
    <<~HTML
      <body style="margin:0;padding:24px;background:#2E3440;color:#D8DEE9;
                   font:13px/1.6 -apple-system,BlinkMacSystemFont,sans-serif">
        <strong style="color:#BF616A">#{CGI.escape_html(label)} #{reached ? 'meldet einen Fehler' : 'nicht erreichbar'}</strong>
        <p style="margin:.6em 0 0">#{CGI.escape_html(message)}</p>
      </body>
    HTML
  end

  def notes_panel_html(files, source_id)
    nav = if files.empty?
            '<div class="notes-empty">Keine Dateien</div>'
          else
            files.map do |f|
              escaped = CGI.escape_html(f)
              %(<div class="note-item" data-source="#{CGI.escape_html(source_id)}" data-file="#{escaped}">#{escaped}</div>)
            end.join
          end

    <<~HTML
      <div class="notes-layout">
        <div class="notes-nav" id="notes-nav">#{nav}</div>
        <div class="notes-content" id="notes-content">
          <div class="notes-placeholder">Datei wählen</div>
        </div>
      </div>
    HTML
  end

  ICONS_DIR = File.join(ASSETS_DIR, 'icons')

  # Renders an icon: emoji directly, mdi:<name> as inline SVG. Inline SVG
  # allows CSS color control via currentColor — no filter trick needed. SVG
  # content is cached (one file read per icon).
  # icon_color: named Nord variable (teal, blue, red, grn, yel, pur) or any hex value.
  def render_icon(icon, icon_color, svg_class:, emoji_class:)
    return '' if icon.to_s.empty?
    style = icon_color_style(icon_color)
    if icon.start_with?('mdi:')
      name = icon.sub('mdi:', '').gsub(/[^\w-]/, '')
      svg  = inline_icon(name)
      svg ? %(<span class="#{svg_class}"#{style}>#{svg}</span>) : ''
    else
      %(<span class="#{emoji_class}">#{CGI.escape_html(icon)}</span>)
    end
  end

  def render_btn_icon(icon, _prefix, icon_color = nil)
    render_icon(icon, icon_color, svg_class: 'btn-icon', emoji_class: 'btn-emoji')
  end

  def render_link_icon(icon, icon_color)
    render_icon(icon, icon_color, svg_class: 'link-icon-mdi', emoji_class: 'link-icon')
  end

  ICON_COLOR_VARS = %w[teal blue red grn yel pur n9 n10].freeze

  def icon_color_style(color)
    return '' if color.nil? || color.strip.empty?
    value = ICON_COLOR_VARS.include?(color) ? "var(--#{color})" : color
    %( style="color: #{CGI.escape_html(value)}")
  end

  def inline_icon(name)
    @icon_cache ||= {}
    @icon_cache[name] ||= begin
      path = File.join(ICONS_DIR, "#{name}.svg")
      return nil unless File.exist?(path)
      # rewrite fill to currentColor so CSS controls the colour
      File.read(path).sub(/\bfill="[^"]*"/, '').sub('<path ', '<path fill="currentColor" ')
    end
  end

  def serve_icon(filename)
    path = File.join(ICONS_DIR, filename)
    return Dylan::Response.error(404, "Icon not found") unless File.exist?(path)
    body = Protocol::HTTP::Body::Buffered.wrap(File.binread(path))
    Async::HTTP::Protocol::Response[200,
      { 'content-type' => 'image/svg+xml',
        'cache-control' => 'public, max-age=86400' },
      body]
  end

  def notes_agent
    config['sheets_agent'] || 'mini'
  end

  def default_notes_source
    button = all_buttons.find { |b| b['type'] == 'panel' && b['panel'] == 'notes' }
    button&.dig('source') || 'cheaters'
  end

  def handle_stream_run(id)
    btn = all_buttons.find { |b| b['id'] == id && b['type'] == 'stream' }
    return Dylan::Response.error(404, "Stream '#{CGI.escape_html(id)}' not found") unless btn

    url_parts  = btn['url'].to_s.split('/', 3)
    agent_name = url_parts[1].to_s
    milan_path = url_parts[2] ? "/#{url_parts[2]}" : '/'

    # Errors (including unknown agent) arrive as a stream_error event;
    # app.js shows the message in the output frame.
    Dylan::Response.sse_stream do |body|
      Dylan::Milan.proxy_sse(agent_name, milan_path, body)
    end
  end

  # Returns HTML fragment with job cards for all Milan agents.
  def handle_jobs_view
    all_jobs = Dylan::Milan.agents.each_key.flat_map do |agent_name|
      body = Dylan::Milan.get(agent_name, '/jobs/all').body
      JSON.parse(body.empty? ? '[]' : body).each { |j| j['agent'] = agent_name }
    rescue
      []
    end

    all_jobs.sort_by! { |j| j['ts'] || '' }
    all_jobs.reverse!

    Dylan::Response.html(render_jobs_fragment(all_jobs))
  end

  # ── Widgets (type: widget) ─────────────────────────────────────────────────
  #
  # Passive state tiles. Scripts push their state to a widget inbox, the board
  # shows it. There are two inboxes and they stay two: Dylan's own
  # (lib/widgets.rb, on this machine's disk) and the one of a Milan agent on a
  # Mac, where the Mac's own producers and readers live. The board shows both
  # as one list; for a target both know, the newer state wins.
  #
  # One refresh is **one** request to Milan, no matter how many tiles — the
  # mapping from target to tile happens here.
  #
  # The response carries an ETag over the tile states, so the usual answer to a
  # poll is 304: no render, no transfer. Staleness is part of the ETag input,
  # otherwise a tile that just ran out of its ttl would keep the fresh look
  # until the next push.

  def widget_agent
    config['agent'] || notes_agent
  end

  # The agent's answer has this long; the board polls every few seconds and a
  # sleeping Mac does not refuse, it drops silently.
  WIDGET_AGENT_TIMEOUT = 2
  # After a failed attempt the agent is left alone for this long and the board
  # is served from the kept copy, so a Mac that is off costs one wait per
  # period instead of one per poll.
  WIDGET_AGENT_RETRY = 20

  def handle_widgets(request, host = nil)
    remote, note = agent_widgets
    widgets = merge_widgets(local_widgets, remote)
    etag    = widgets_etag(widgets, note)
    conditional_html(request, etag) { widget_note(note) + render_widget_board(widgets, host) }
  end

  # ── JSON for clients other than the browser ──────────────────────────────
  #
  # A client that keeps its own copy (an app on the phone) fetches these two
  # while Dylan answers and works from the copy while it does not. config.json
  # therefore carries the Milan agents' addresses: with them a client can send
  # a button that points at /<agent>/... straight to that agent.

  def handle_config_json(request)
    agents = Dylan::Milan.agents.to_h { |name, _| [name.to_s, Dylan::Milan.agent_urls(name)] }
    etag   = json_etag('config', config_mtime.to_i, JSON.generate(agents))

    conditional_json(request, etag) do
      {
        'title'    => stage_title,
        'prefix'   => self.class.url_prefix,
        'agents'   => agents,
        'sections' => sections.map { |sec| sec.merge('buttons' => (sec['buttons'] || []).map { |b| button_json(b, agents) }) },
        'links'    => config['links'] || []
      }
    end
  end

  # The button as the YAML has it, plus `milan` when its url names an agent:
  # the agent and the path to ask it for directly.
  def button_json(btn, agents)
    _, agent, rest = btn['url'].to_s.split('/', 3)
    return btn unless agent && agents.key?(agent)

    btn.merge('milan' => { 'agent' => agent, 'path' => "/#{rest}" })
  end

  def handle_board_json(request)
    remote, note = agent_widgets
    widgets = merge_widgets(local_widgets, remote)
    etag    = json_etag('board', widgets_etag(widgets, note))

    conditional_json(request, etag) do
      {
        'note'     => note,
        'sections' => widget_groups(widgets).map do |group|
          { 'title' => group[:title], 'tiles' => group[:tiles].map { |btn, widget, target| tile_json(btn, widget, target) } }
        end
      }
    end
  end

  # Text stays as pushed, ANSI colours included: the client decides how to
  # show it. Label, icon and doc follow the same precedence as the HTML tile.
  def tile_json(btn, widget, target)
    widget ||= {}
    {
      'target'     => target,
      'label'      => (btn['label'] || widget['title'] || target).to_s,
      'icon'       => (btn['icon'] || widget['icon']).to_s,
      'color'      => (widget['color'] || btn['color']).to_s,
      'text'       => widget['text'].to_s,
      'updated_at' => widget['updated_at']&.to_i,
      'ttl'        => widget['ttl']&.to_i,
      'progress'   => widget['progress']&.to_i,
      'stale'      => stale?(widget),
      'empty'      => widget.empty?,
      'doc'        => btn['doc']
    }.compact
  end

  def json_etag(*parts)
    %("#{Digest::SHA256.hexdigest(parts.join('|'))[0, 16]}")
  end

  def conditional_json(request, etag)
    inm = Array(request.headers['if-none-match']).flatten.join(',')
    if !inm.empty? && (inm == '*' || inm.include?(etag))
      return Async::HTTP::Protocol::Response[304, { 'etag' => etag }, []]
    end

    Async::HTTP::Protocol::Response[200,
      { 'content-type'  => 'application/json; charset=UTF-8',
        'etag'          => etag,
        'cache-control' => 'no-cache' },
      Protocol::HTTP::Body::Buffered.wrap(JSON.generate(yield))]
  end

  def local_widgets
    defined?(Dylan::Widgets) ? Dylan::Widgets.all : []
  rescue StandardError => e
    warn "[Stage] widget store: #{e.message}"
    []
  end

  # Milan's tiles, and a note when they are not fresh from the agent. Every
  # good answer is kept on disk; when the agent does not answer, the board
  # shows that copy and the tiles grey out through their own ttl — "silent
  # since" is the better report than an error page. Without a copy there is
  # nothing to show but the note.
  def agent_widgets
    agent = widget_agent
    return [[], nil] if agent.to_s.empty?

    if @widget_agent_down && Time.now - @widget_agent_down < WIDGET_AGENT_RETRY
      return kept_widgets(agent)
    end

    body = within(WIDGET_AGENT_TIMEOUT) { Dylan::Milan.get!(agent, '/widgets').body }
    list = JSON.parse(body.empty? ? '[]' : body)
    list = [] unless list.is_a?(Array)
    @widget_agent_down = nil
    keep_widgets(agent, body)
    [list, nil]
  rescue Dylan::Milan::UnknownAgentError
    [[], "Widget agent not configured: #{agent}"]
  rescue Dylan::Milan::UnreachableError, Dylan::Milan::ErrorResponse, Async::TimeoutError, JSON::ParserError
    @widget_agent_down = Time.now
    kept_widgets(agent)
  end

  def widget_cache_path(agent)
    dir = defined?(Dylan::Widgets) ? File.dirname(Dylan::Widgets.dir) : File.join(__dir__, '..', '..', 'data')
    File.join(dir, "widgets-#{agent.to_s.gsub(/[^\w-]/, '_')}.cache.json")
  end

  # Written only when the answer changed: the usual poll finds the same states.
  def keep_widgets(agent, body)
    return if body == @widget_kept_body

    path = widget_cache_path(agent)
    File.write("#{path}.tmp", body)
    File.rename("#{path}.tmp", path)
    @widget_kept_body = body
  rescue SystemCallError => e
    warn "[Stage] widget cache: #{e.message}"
  end

  def kept_widgets(agent)
    path = widget_cache_path(agent)
    list = JSON.parse(File.read(path, encoding: 'UTF-8'))
    list = [] unless list.is_a?(Array)
    [list, "#{agent} does not answer · its tiles as of #{File.mtime(path).strftime('%d.%m. %H:%M')}"]
  rescue SystemCallError, JSON::ParserError
    [[], "#{agent} does not answer · no earlier tiles kept"]
  end

  # One list from both inboxes. For a target both know, the newer state wins;
  # the order is the one each inbox would give on its own.
  def merge_widgets(local, remote)
    by_target = {}
    (remote + local).each do |widget|
      target = widget['target'].to_s
      known  = by_target[target]
      by_target[target] = widget if known.nil? || widget['updated_at'].to_i >= known['updated_at'].to_i
    end
    by_target.values.sort_by { |w| [w['sort'].to_i, w['target'].to_s] }
  end

  def widget_note(note)
    note ? %(<div class="tile-note">#{CGI.escape_html(note)}</div>) : ''
  end

  # Die mtime dieser Datei, einmal beim Laden gelesen. Ruby-Code greift
  # ohnehin erst nach dem Neustart des Prozesses — der Wert ist danach also
  # automatisch der des frisch deployten Renderers.
  RENDERER_MTIME = File.mtime(__FILE__).to_i

  # Config mtime is part of the digest: renaming a tile in the YAML must show
  # up even when no script has pushed since.
  #
  # Und die Quelle des Renderers: nach einem Deploy liefert derselbe Zustand
  # anderes Markup. Ohne sie antwortet der Server auf den nächsten Poll mit
  # 304 und der Browser zeigt die alte Kachelfassung weiter — nach dem Umbau
  # auf das flache Board (29.08.) kamen so die alten Sektionsüberschriften
  # zurück.
  def widgets_etag(widgets, note = nil)
    material = widgets.map do |widget|
      [widget['target'], widget['updated_at'], stale?(widget) ? 1 : 0].join(':')
    end
    digest = [RENDERER_MTIME, config_mtime.to_i, note.to_s, *material].join('|')
    %("#{Digest::SHA256.hexdigest(digest)[0, 16]}")
  end

  def stale?(widget)
    ttl = widget['ttl'].to_i
    return false if ttl <= 0
    Time.now.to_i > widget['updated_at'].to_i + ttl
  end

  # Sections keep their order from the YAML; `discover: true` appends every
  # target an inbox knows that no configured tile claims — that saves maintaining
  # the YAML for throwaway targets.
  #
  # Jede Sektion ist ein eigener Spaltenblock, ihr Titel steht als
  # Überschrift darüber — nicht im Spaltenfluss, sonst landet er unten in
  # einer Spalte und seine Kacheln oben in der nächsten. So bleibt jede Kachel
  # gleich breit, und der Umbruch in style.css gilt pro Sektion. Sektionen
  # ohne Kachel fallen weg, eine ohne `title` steht ohne Überschrift.
  def render_widget_board(widgets, host = nil)
    groups = widget_groups(widgets).map do |group|
      tiles = group[:tiles].map { |btn, widget, target| render_widget_tile(btn, widget, target, host) }
      title = group[:title]
      head  = title.empty? ? '' : %(<h3 class="tile-section">#{CGI.escape_html(title)}</h3>)
      %(<section class="tile-group">#{head}<div class="tile-board">#{tiles.join}</div></section>)
    end

    return '<div class="tile-empty">Keine Kacheln.</div>' if groups.empty?
    groups.join
  end

  # The board's layout, shared by the HTML board and board.json: one entry per
  # section that has tiles, each tile as [button, widget state, target]. A
  # discovered tile has an empty button, a configured tile without a push has
  # a nil state.
  def widget_groups(widgets)
    by_target = widgets.each_with_object({}) { |w, acc| acc[w['target'].to_s] = w }
    claimed   = all_buttons.select { |b| b['type'] == 'widget' }
                           .map    { |b| (b['target'] || b['id']).to_s }

    sections.filter_map do |sec|
      tiles = (sec['buttons'] || []).select { |b| b['type'] == 'widget' }.map do |btn|
        target = (btn['target'] || btn['id']).to_s
        [btn, by_target[target], target]
      end

      if sec['discover']
        tiles += (widgets.map { |w| w['target'].to_s } - claimed).map do |target|
          [{}, by_target[target], target]
        end
      end
      next if tiles.empty?

      { title: sec['title'].to_s.strip, tiles: tiles }
    end
  end

  # A configured tile without data still gets drawn — an empty slot says
  # "nothing has run yet", a missing slot says nothing at all.
  def render_widget_tile(btn, widget, target, host = nil)
    widget ||= {}
    label = btn['label'] || widget['title'] || target
    icon  = (btn['icon'] || widget['icon']).to_s
    color = (widget['color'] || btn['color']).to_s
    text  = widget['text'].to_s
    empty = widget.empty?

    classes = ['tile']
    classes << 'stale' if stale?(widget)
    classes << 'empty' if empty

    <<~TILE
      <div class="#{classes.join(' ')}" data-target="#{CGI.escape_html(target)}">
        <div class="tile-head">
          #{widget_dot(color)}#{widget_icon(icon)}
          <span class="tile-label">#{CGI.escape_html(label.to_s)}</span>
          <span class="tile-time">#{widget_time(widget)}</span>#{widget_doc(btn['doc'], label, host)}
        </div>
        <div class="tile-text">#{empty ? '–' : render_tile_text(text)}</div>
        #{widget_bar(widget['progress'])}
      </div>
    TILE
  end

  # Ohne den Renderer bleibt der Text lesbar — nur eben ohne Farben, und mit
  # sichtbaren Escape-Sequenzen statt stillschweigend eingeschleustem Markup.
  def render_tile_text(text)
    defined?(Dylan::Ansi) ? Dylan::Ansi.to_html(text) : CGI.escape_html(text)
  end

  # Icon names are Dylan's own short vocabulary (download, check, warn …),
  # resolved against the shared icon set. An unknown name renders nothing —
  # never an error, and never a broken image.
  def widget_icon(name)
    return '' unless name.match?(/\A[\w-]{1,32}\z/)
    svg = inline_icon(name)
    svg ? %(<span class="btn-icon">#{svg}</span>) : ''
  end

  def widget_dot(color)
    return '' if color.empty?
    return '' unless color.match?(/\A(#[0-9a-fA-F]{3,8}|[a-z]{3,20})\z/)
    %(<span class="tile-dot" style="background: #{color}"></span>)
  end

  # Clock time of the last state, not "4 minutes ago": for a slow state that is
  # the normal and correct answer, and an absolute time does not churn the ETag
  # once a minute.
  def widget_time(widget)
    stamp = widget['updated_at'].to_i
    return '' if stamp.zero?
    Time.at(stamp).strftime('%H:%M')
  end

  # The doc link comes from the YAML and never from the push. A tile shows a
  # state; where that state is explained is a property of the display. Read it
  # from the widget instead and any producer could hang links in the interface.
  #
  # http(s) and site-relative only — the vocabulary of a documentation link,
  # and nothing that executes.
  def widget_doc(url, label, host = nil)
    url = url.to_s
    return '' if url.empty?
    return '' unless url.start_with?('/') || url.match?(%r{\Ahttps?://}i)

    attr  = external_link?(url, host) ? ' target="_blank" rel="noopener"' : ''
    title = "Doku: #{label}"
    %(<a class="tile-doc" href="#{CGI.escape_html(url)}"#{attr} ) +
      %(title="#{CGI.escape_html(title)}" aria-label="#{CGI.escape_html(title)}">&#9432;</a>)
  end

  def widget_bar(progress)
    return '' if progress.nil?
    pct = progress.to_i.clamp(0, 100)
    %(<div class="tile-bar"><div class="tile-bar-fill" style="width: #{pct}%"></div></div>) +
      %(<div class="tile-pct">#{pct}%</div>)
  end

  # Poll interval for a `panel: widget` button — configured per button via
  # `refresh:`, not per stage: the interval is a property of that panel now.
  WIDGET_REFRESH_DEFAULT = 3

  def panel_refresh(btn)
    seconds = btn['refresh'].to_i
    seconds.positive? ? seconds : WIDGET_REFRESH_DEFAULT
  end

  # ── Jobs fragment ──────────────────────────────────────────────────────────

  def render_jobs_fragment(jobs)
    return "<div class='jobs-empty'>Keine Jobs gefunden.</div>" if jobs.empty?

    cards = jobs.map do |job|
      ok     = job['exit_ok']
      ack    = job['acknowledged']
      state  = ok ? 'ok' : 'error'
      icon   = ok ? '✓' : '✗'
      ts_raw = job['ts']
      ts     = ts_raw ? Time.parse(ts_raw).strftime('%d.%m. %H:%M:%S') : '?'
      agent  = CGI.escape_html(job['agent'].to_s)
      script = CGI.escape_html(job['script'].to_s)

      <<~CARD
        <div class="job-card #{state}#{ack ? ' ack' : ''}">
          <div class="job-header">
            <span class="job-icon">#{icon}</span>
            <span class="job-script">#{script}</span>
            <span class="job-agent">#{agent}</span>
          </div>
          <div class="job-meta">#{CGI.escape_html(ts)}#{ack ? ' · erledigt' : ' · ausstehend'}</div>
        </div>
      CARD
    end.join("\n")

    "<div class='jobs-list'>#{cards}</div>"
  end

  # ── Config ─────────────────────────────────────────────────────────────────

  def stage_title
    config['title'] || 'Stage'
  end

  def sections
    config['sections'] || []
  end

  def all_buttons
    sections.flat_map { |s| s['buttons'] || [] }
  end

  # Link grid (Flame replacement): one list of {label, url, icon} per section.
  # `links:` is a flat array (the default/only source) unless a button names a
  # second one via `source:` — then `links:` becomes a hash keyed by source
  # name. HTML for the panel comes from render_link_grid below.
  def link_sections(source = nil)
    raw  = config['links']
    list = raw.is_a?(Hash) ? (raw[source.to_s] || raw['default'] || []) : (raw || [])
    list.map do |sec|
      items = (sec['items'] || []).map do |it|
        item = {
          'label' => it['label'].to_s,
          'url'   => it['url'].to_s,
          'icon'  => it['icon'].to_s
        }
        item['icon_color'] = it['icon_color'].to_s if it['icon_color']
        item
      end
      { 'title' => sec['title'].to_s, 'items' => items }
    end
  end

  def render_link_grid(source = nil, host = nil)
    blocks = link_sections(source).filter_map do |sec|
      next if sec['items'].empty?
      items = sec['items'].map { |it| render_link_card(it, host) }.join
      %(<h3 class="link-grid-title">#{CGI.escape_html(sec['title'])}</h3>) +
        %(<div class="link-grid">#{items}</div>)
    end
    return '<div class="link-grid-empty">Keine Links konfiguriert.</div>' if blocks.empty?
    %(<div class="link-grid-wrap">#{blocks.join}</div>)
  end

  def render_link_card(item, host = nil)
    url  = item['url']
    attr = external_link?(url, host) ? ' target="_blank" rel="noopener"' : ''
    icon = render_link_icon(item['icon'], item['icon_color'])
    %(<a class="link-card" href="#{CGI.escape_html(url)}"#{attr}>#{icon}<span class="link-label">#{CGI.escape_html(item['label'])}</span></a>)
  end

  # A new tab is for links that leave this instance. Relative URLs never do;
  # an absolute one only when its host differs from the one the page was
  # requested under — otherwise /monitor and http://dy.lan/monitor would
  # behave differently for no visible reason.
  def external_link?(url, host = nil)
    return false unless url.match?(%r{\A[a-z][a-z0-9+.\-]*:}i)
    return true if host.to_s.empty?

    target = begin
      URI.parse(url).host
    rescue URI::InvalidURIError
      nil
    end
    return true if target.nil?  # shortcuts://, mailto: — not this instance either

    !target.casecmp?(host.to_s.split(':').first.to_s)
  end

  # ── Sidebar ────────────────────────────────────────────────────────────────

  def render_sidebar(active: nil)
    html = +''
    sections.each do |sec|
      # Widget tiles are read, not pressed — they live in the board panel, and
      # a section holding nothing else does not need a sidebar heading.
      buttons = (sec['buttons'] || []).reject { |b| b['type'] == 'widget' }
      next if buttons.empty?

      html << %(<div class="section">\n)
      html << %(<div class="section-title">#{CGI.escape_html(sec['title'].to_s)}</div>\n)
      buttons.each do |btn|
        id          = CGI.escape_html(btn['id'].to_s)
        label       = CGI.escape_html(btn['label'].to_s)
        url         = CGI.escape_html(btn['url'].to_s)
        placeholder = CGI.escape_html(btn['placeholder'].to_s)
        type = case btn['type']
               when 'stream' then 'stream'
               when 'input'  then 'input'
               when 'panel'  then 'panel'
               else               'action'
               end
        source       = CGI.escape_html(btn['source'].to_s)
        format       = CGI.escape_html(btn['format'].to_s)
        icon_html    = render_btn_icon(btn['icon'].to_s, self.class.url_prefix, btn['icon_color'])
        agent        = badge_agent_for(btn)
        agent_attr   = agent ? %( data-agent="#{CGI.escape_html(agent)}") : ''
        badge_html   = agent ? %(<span class="agent-badge" data-agent="#{CGI.escape_html(agent)}">#{CGI.escape_html(agent)}</span>) : ''
        panel_attr   = type == 'panel' ? %( data-panel="#{CGI.escape_html(btn['panel'].to_s)}") : ''
        refresh_attr = (type == 'panel' && btn['panel'] == 'widget') ? %( data-refresh="#{panel_refresh(btn)}") : ''
        active_class = (active && btn['id'].to_s == active.to_s) ? ' active' : ''
        html << <<~BTN
          <button class="btn btn-#{type}#{active_class}"
                  data-id="#{id}" data-type="#{type}"
                  data-url="#{url}" data-placeholder="#{placeholder}"
                  data-source="#{source}" data-format="#{format}"#{panel_attr}#{refresh_attr}#{agent_attr}>#{badge_html}#{icon_html}#{label}</button>
        BTN
      end
      html << %(</div>\n)
    end
    html
  end

  # Which agent gets the badge for this button?
  # - action/stream/input:    derived from the first URL segment
  # - panel:notes:            uses the configured sheets_agent (default: mini)
  # - panel:jobs:             aggregates all agents → no single badge
  # Returns nil if no Milan agent can be associated.
  def badge_agent_for(btn)
    kind = btn['type'] == 'panel' ? btn['panel'] : btn['type']
    case kind
    when 'notes'
      candidate = notes_agent
      Dylan::Milan.agents.key?(candidate) ? candidate : nil
    when 'jobs'
      nil
    else
      milan_agent_in_url(btn['url'])
    end
  end

  # First URL segment if it matches a configured Milan agent name.
  def milan_agent_in_url(url)
    return nil if url.to_s.empty?
    segment = url.to_s.sub(%r{^/}, '').split('/').first
    return nil if segment.nil? || segment.empty?
    Dylan::Milan.agents.key?(segment) ? segment : nil
  end

  # ── HTML ───────────────────────────────────────────────────────────────────

  def render_html(active_panel_id = nil)
    # Template is loaded once and the instance-specific {{PREFIX}} placeholder
    # is substituted on first render — subsequent renders only replace the
    # dynamic fields (title, sidebar, active panel).
    @html_template ||= File.read(File.join(ASSETS_DIR, 'index.html'))
                            .gsub('{{PREFIX}}', self.class.url_prefix)
    panel_id = active_panel_id || default_panel&.dig('id')
    @html_template.gsub('{{TITLE}}',        CGI.escape_html(stage_title))
                  .gsub('{{ACTIVE_PANEL}}', CGI.escape_html(panel_id.to_s))
                  .gsub('{{SIDEBAR}}',      render_sidebar(active: panel_id))
  end
end

# ── Concrete instances ──────────────────────────────────────────────────────
#
# StageBase is abstract — concrete instances live in separate plugin files.
# Each instance gets its own URL prefix and YAML config file. Examples:
#
#   class MyStage < StageBase
#     pattern         %r{^/mystage(/|\?|$)}
#     url_prefix      '/mystage'
#     config_file     'mystage.yaml'
#     config_section  'stage'
#   end
#
# Shipped with Dylan:
#   - `plugins/core/91-manage.rb` — Stage instance at /manage, wired to the
#     maintenance endpoints (routes, stats, ...).
#
# Custom instances typically go in `plugins/custom/` with priority > 55
# so they load after StageBase.
