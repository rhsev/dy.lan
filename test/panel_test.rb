# frozen_string_literal: true

# ruby test/panel_test.rb
#
# Deckt den Panel-Teil von StageBase ab: Panel-Auflösung (id → Renderer,
# unbekannte id → 404), render_link_grid, und den Kachel-Teil (Zuordnung
# Target → Kachel, discover, ttl-Ausgrauen, ETag — der Normalfall eines
# Board-Polls ist ein 304). Kein HTTP-Server im Spiel — Milan wird gestubbt.

require 'minitest/autorun'
require 'json'
require_relative '../lib/plugin'
require_relative '../lib/response'
require_relative '../lib/static_assets'
require_relative '../lib/milan'
require_relative '../lib/milan_double'
require_relative '../lib/ansi'
require_relative '../lib/widgets'
require 'tmpdir'
require_relative '../plugins/core/55-stage'

# Stage-Instanz mit Config aus dem Test statt aus einer YAML-Datei.
class TestStage < StageBase
  pattern    %r{^/stage}
  url_prefix '/stage'

  def initialize(config)
    super()
    @test_config = config
  end

  def config = @test_config
  def config_mtime = 0
end

FakeRequest = Struct.new(:headers)

class PanelTest < Minitest::Test
  def setup
    @now   = Time.now.to_i
    @milan = Dylan::MilanDouble.use
    # Dylan's own inbox and the kept copy of Milan's answer live under here.
    @data  = Dir.mktmpdir('dylan-panel')
    Dylan::Widgets.dir = File.join(@data, 'widgets')
  end

  def teardown
    Dylan::MilanDouble.reset
    Dylan::Widgets.dir = nil
    FileUtils.remove_entry(@data)
  end

  def stage(sections, extra = {})
    TestStage.new({ 'title' => 'Stage', 'agent' => 'mini', 'sections' => sections }.merge(extra))
  end

  def widget(target, **fields)
    { 'target' => target, 'updated_at' => @now }.merge(fields.transform_keys(&:to_s))
  end

  # Ruft /widgets auf und gibt [status, headers, body] zurück.
  def get_widgets(stg, widgets, headers = {}, host = nil)
    @milan.respond(body: JSON.generate(widgets))
    response = stg.send(:handle_widgets, FakeRequest.new(headers), host)
    body = +''
    while (chunk = response.body&.read)
      body << chunk
    end
    [response.status, response.headers, body]
  end

  # headers[] liefert je nach Weg String oder Array — normalisieren.
  def vary(response) = Array(response.headers['vary']).flatten.join(',')

  def tile_section
    [{ 'title' => 'Läuft',
       'buttons' => [{ 'id' => 'copy', 'type' => 'widget', 'target' => 'copy', 'label' => 'Backup' }] }]
  end

  # ── Kacheln ──────────────────────────────────────────────────────────────

  # Jede Sektion wird ein eigener Spaltenblock mit ihrem Titel darüber, in
  # der Reihenfolge der YAML.
  def test_board_groups_tiles_under_section_titles
    sections = [{ 'title' => 'Läuft',
                  'buttons' => [{ 'id' => 'a', 'type' => 'widget', 'target' => 'a' }] },
                { 'title' => 'Zustand',
                  'buttons' => [{ 'id' => 'na', 'type' => 'widget', 'target' => 'na' }] }]
    _, _, html = get_widgets(stage(sections), [])

    assert_equal 2, html.scan('class="tile-board"').size
    assert_includes html, '<h3 class="tile-section">Läuft</h3>'
    assert_operator html.index('Läuft'), :<, html.index('data-target="a"')
    assert_operator html.index('data-target="a"'), :<, html.index('Zustand')
    assert_operator html.index('Zustand'), :<, html.index('data-target="na"')
  end

  # Eine Sektion ohne Kachel (Buttons, leeres discover) hinterlässt keine
  # verwaiste Überschrift; eine ohne Titel steht ohne Überschrift.
  def test_board_skips_empty_sections_and_untitled_heads
    sections = [{ 'title' => 'Aktionen',
                  'buttons' => [{ 'id' => 'x', 'type' => 'action', 'url' => '/x' }] },
                { 'buttons' => [{ 'id' => 'a', 'type' => 'widget', 'target' => 'a' }] },
                { 'title' => 'Sonstiges', 'discover' => true }]
    _, _, html = get_widgets(stage(sections), [widget('a')])

    refute_includes html, 'Aktionen'
    refute_includes html, 'Sonstiges'
    refute_includes html, 'tile-section'
    assert_equal 1, html.scan('class="tile-board"').size
  end

  def test_section_title_is_escaped
    sections = [{ 'title' => '<b>x</b>',
                  'buttons' => [{ 'id' => 'a', 'type' => 'widget', 'target' => 'a' }] }]
    _, _, html = get_widgets(stage(sections), [])

    assert_includes html, '&lt;b&gt;x&lt;/b&gt;'
  end

  # discover-Kacheln hängen an ihrer Sektion, nicht am Ende des Boards —
  # sonst wandert eine Wegwerf-Kachel vor die konfigurierten der Sektion.
  def test_discovered_tiles_follow_their_section
    sections = [{ 'title' => 'Sonstiges', 'discover' => true },
                { 'title' => 'Zustand',
                  'buttons' => [{ 'id' => 'na', 'type' => 'widget', 'target' => 'na' }] }]
    _, _, html = get_widgets(stage(sections), [widget('spontan'), widget('na')])

    assert_operator html.index('data-target="spontan"'), :<, html.index('data-target="na"')
  end

  def test_tile_shows_pushed_state
    status, _, html = get_widgets(stage(tile_section),
                                  [widget('copy', text: 'archive.zip', progress: 42, ttl: 120)])

    assert_equal 200, status
    assert_includes html, 'data-target="copy"'
    assert_includes html, 'Backup'          # Label aus der YAML
    assert_includes html, 'archive.zip'
    assert_includes html, 'width: 42%'
    refute_includes html, 'stale'
  end

  # Eine konfigurierte Kachel ohne Daten bleibt sichtbar: ein leerer Platz sagt
  # „hier lief noch nichts", ein fehlender Platz sagt gar nichts.
  def test_configured_tile_without_data_still_renders
    _, _, html = get_widgets(stage(tile_section), [])
    assert_includes html, 'data-target="copy"'
    assert_includes html, 'class="tile empty"'
  end

  # ttl abgelaufen = etwas, das laufen sollte, tut es nicht mehr. Muss als tot
  # erkennbar sein, sonst liest man alte Zahlen für aktuelle.
  def test_expired_ttl_greys_out
    stale = widget('copy', text: 'archive.zip', ttl: 60, updated_at: @now - 600)
    _, _, html = get_widgets(stage(tile_section), [stale])
    assert_includes html, 'tile stale'

    fresh = widget('copy', text: 'archive.zip', ttl: 60)
    _, _, html = get_widgets(stage(tile_section), [fresh])
    refute_includes html, 'tile stale'
  end

  # Ohne ttl ist „vor 4 Minuten" die normale und richtige Antwort, kein Fehler.
  def test_without_ttl_never_goes_stale
    old = widget('na', text: '3 Aufgaben', updated_at: @now - 86_400, color: '#34c759')
    sections = [{ 'title' => 'Zustand',
                  'buttons' => [{ 'id' => 'na', 'type' => 'widget', 'target' => 'na' }] }]
    _, _, html = get_widgets(stage(sections), [old])

    refute_includes html, 'stale'
    assert_includes html, 'background: #34c759'
    assert_includes html, Time.at(@now - 86_400).strftime('%H:%M')
  end

  def test_discover_shows_unclaimed_targets
    sections = tile_section + [{ 'title' => 'Sonstiges', 'discover' => true }]
    _, _, html = get_widgets(stage(sections),
                             [widget('copy', text: 'a'), widget('wegwerf', text: 'b')])

    assert_includes html, 'data-target="wegwerf"'
    assert_equal 1, html.scan('data-target="copy"').size, 'discover darf keine Kachel doppeln'
  end

  # ── Info-Knopf ───────────────────────────────────────────────────────────

  def doc_section(doc)
    [{ 'title' => 'Läuft',
       'buttons' => [{ 'id' => 'copy', 'type' => 'widget', 'target' => 'copy',
                       'label' => 'Backup', 'doc' => doc }] }]
  end

  def test_doc_link_renders_from_yaml
    _, _, html = get_widgets(stage(doc_section('https://example.org/restic')),
                             [widget('copy', text: 'ok')], {}, 'dy.lan')

    assert_includes html, 'class="tile-doc"'
    assert_includes html, 'href="https://example.org/restic"'
    assert_includes html, 'target="_blank"'
    assert_includes html, 'Doku: Backup'
  end

  # Ein Link auf diese Instanz bleibt im selben Tab — sonst verhielten sich
  # /monitor und http://dy.lan/monitor ohne sichtbaren Grund verschieden.
  def test_relative_doc_link_stays_in_tab
    _, _, html = get_widgets(stage(doc_section('/monitor')),
                             [widget('copy', text: 'ok')], {}, 'dy.lan')

    assert_includes html, 'href="/monitor"'
    refute_includes html, 'target="_blank"'
  end

  def test_tile_without_doc_has_no_button
    _, _, html = get_widgets(stage(tile_section), [widget('copy', text: 'ok')])
    refute_includes html, 'tile-doc'
  end

  # Der Doku-Link gehört der Anzeige. Käme er aus dem Push, dürfte jeder
  # Produzent Links in die Oberfläche hängen.
  def test_doc_link_is_never_taken_from_the_push
    _, _, html = get_widgets(stage(tile_section),
                             [widget('copy', text: 'ok', doc: 'https://evil.example/x')])

    refute_includes html, 'tile-doc'
    refute_includes html, 'evil.example'
  end

  def test_doc_link_rejects_non_http_schemes
    ['javascript:alert(1)', 'data:text/html,x', 'shortcuts://run'].each do |url|
      _, _, html = get_widgets(stage(doc_section(url)), [widget('copy', text: 'ok')])
      refute_includes html, 'tile-doc', "#{url} darf keinen Knopf rendern"
    end
  end

  def test_ansi_and_escaping_in_tile_text
    _, _, html = get_widgets(stage(tile_section), [widget('copy', text: "\e[32mok\e[0m <b>")])
    assert_includes html, '<span class="ansi-fg-green">ok</span>'
    assert_includes html, '&lt;b&gt;'
    refute_includes html, '<b>'
  end

  # Ein Board-Refresh ist ein Request an Milan, egal wie viele Kacheln.
  def test_one_milan_request_per_refresh
    sections = [{ 'title' => 'Alle',
                  'buttons' => %w[a b c].map { |t| { 'id' => t, 'type' => 'widget', 'target' => t } } }]
    get_widgets(stage(sections), %w[a b c].map { |t| widget(t, text: t) })
    assert_equal [[:get, 'mini', '/widgets']], @milan.calls
  end

  # ── ETag ───────────────────────────────────────────────────────────────────

  def test_unchanged_state_answers_304
    widgets = [widget('copy', text: 'archive.zip', progress: 10)]
    _, headers, = get_widgets(stage(tile_section), widgets)
    etag = headers['etag']
    refute_nil etag

    status, _, body = get_widgets(stage(tile_section), widgets, 'if-none-match' => etag)
    assert_equal 304, status
    assert_empty body
  end

  def test_new_push_changes_the_etag
    _, first, = get_widgets(stage(tile_section), [widget('copy', text: 'a')])
    _, second, = get_widgets(stage(tile_section),
                             [widget('copy', text: 'b', updated_at: @now + 1)])
    refute_equal first['etag'], second['etag']
  end

  # Sonst behielte eine gerade abgelaufene Kachel das frische Aussehen bis zum
  # nächsten Push — der Zeitpunkt, an dem man am ehesten hinschaut.
  # Gleicher Stand, gleicher Push-Zeitpunkt — nur einmal noch innerhalb der ttl
  # und einmal darüber hinaus. Der ETag muss das unterscheiden.
  def test_expiring_changes_the_etag_without_a_push
    pushed_at = @now - 30
    fresh   = widget('copy', text: 'läuft', ttl: 60,  updated_at: pushed_at)
    expired = widget('copy', text: 'läuft', ttl: 10,  updated_at: pushed_at)

    _, before, = get_widgets(stage(tile_section), [fresh])
    _, after,  = get_widgets(stage(tile_section), [expired])
    refute_equal before['etag'], after['etag']
  end

  # ── Sidebar ────────────────────────────────────────────────────────────────

  # Kacheln will man ansehen, nicht drücken: in der Sidebar haben sie nichts
  # verloren — und eine Section, die nur aus Kacheln besteht, auch keinen Titel.
  def test_widget_buttons_stay_out_of_the_sidebar
    sections = tile_section + [{ 'title' => 'Actions',
                                 'buttons' => [{ 'id' => 'hello', 'type' => 'action', 'label' => 'Hallo' }] }]
    sidebar = stage(sections).send(:render_sidebar)

    refute_includes sidebar, 'Backup'
    refute_includes sidebar, 'Läuft'
    assert_includes sidebar, 'Hallo'
  end

  # Ein panel-Button trägt seinen Renderer und (bei panel: widget) sein
  # Poll-Intervall als data-Attribute — das JS braucht keinen globalen Zustand.
  def test_panel_button_carries_panel_and_refresh_attrs
    sections = [{ 'title' => 'Ansichten',
                  'buttons' => [
                    { 'id' => 'links', 'type' => 'panel', 'panel' => 'links', 'label' => 'Links', 'default' => true },
                    { 'id' => 'board', 'type' => 'panel', 'panel' => 'widget', 'label' => 'Board', 'refresh' => 7 }
                  ] }]
    sidebar = stage(sections).send(:render_sidebar, active: 'links')

    assert_includes sidebar, 'data-panel="links"'
    assert_includes sidebar, 'data-panel="widget"'
    assert_includes sidebar, 'data-refresh="7"'
    assert_includes sidebar, 'btn btn-panel active'
  end

  # ── Panel-Auflösung (id → Renderer) ────────────────────────────────────────

  def panel_sections
    [{ 'title' => 'Ansichten',
       'buttons' => [
         { 'id' => 'links', 'type' => 'panel', 'panel' => 'links', 'default' => true },
         { 'id' => 'board', 'type' => 'panel', 'panel' => 'widget' },
         { 'id' => 'jobs',  'type' => 'panel', 'panel' => 'jobs' },
         { 'id' => 'notes', 'type' => 'panel', 'panel' => 'notes', 'source' => 'cheaters' },
         { 'id' => 'action_only', 'type' => 'action', 'url' => '/mini/hello' }
       ] }]
  end

  def test_unknown_panel_id_is_404
    response = stage(panel_sections).send(:handle_panel, 'nope', FakeRequest.new({}))
    assert_equal 404, response.status
  end

  # Eine bestehende id mit einem anderen Typ ist kein Panel — auch 404, nicht
  # etwa ein Fallback auf irgendeine Aktion.
  def test_non_panel_button_id_is_404
    response = stage(panel_sections).send(:handle_panel, 'action_only', FakeRequest.new({}))
    assert_equal 404, response.status
  end

  def test_panel_widget_dispatches_to_widget_board
    @milan.respond(body: JSON.generate([]))
    response = stage(panel_sections).send(:handle_panel, 'board', FakeRequest.new({}))
    assert_equal 200, response.status
  end

  def test_panel_jobs_dispatches_to_jobs_fragment
    @milan.respond(body: JSON.generate([]))  # /jobs/all pro Agent — leere Liste reicht für den Dispatch-Test
    response = stage(panel_sections).send(:handle_panel, 'jobs', FakeRequest.new({}))
    assert_equal 200, response.status
  end

  def test_panel_notes_dispatches_to_notes_panel
    @milan.respond(body: JSON.generate(['a.md', 'b.md']))
    response = stage(panel_sections).send(:handle_panel, 'notes', FakeRequest.new({}))
    body = response.body.read
    assert_includes body, 'data-file="a.md"'
    assert_includes body, 'data-source="cheaters"'
  end

  # Dieselbe URL liefert je nach X-Requested-With ein Fragment oder die ganze
  # Seite — ohne Vary reicht ein Cache irgendwann das eine fürs andere durch.
  def test_panel_answers_vary_on_every_branch
    @milan.respond(body: JSON.generate([]))
    stg = stage(panel_sections)

    %w[links board jobs notes].each do |id|
      response = stg.send(:handle_panel, id, FakeRequest.new({}))
      assert_equal 'x-requested-with', vary(response), "Panel '#{id}' ohne Vary"
    end

    etag = Array(stg.send(:handle_panel, 'links', FakeRequest.new({})).headers['etag']).flatten.first
    not_modified = stg.send(:handle_panel, 'links', FakeRequest.new({ 'if-none-match' => etag }))
    assert_equal 304, not_modified.status
    assert_equal 'x-requested-with', vary(not_modified), '304 muss denselben Cache-Key tragen'
  end

  # ── Links-Grid ─────────────────────────────────────────────────────────────

  def test_render_link_grid_renders_sections_and_cards
    stg = stage([], 'links' => [
                   { 'title' => 'Dylan',
                     'items' => [{ 'label' => 'Reload', 'url' => '/reload', 'icon' => 'mdi:reload' }] }
                 ])
    html = stg.send(:render_link_grid)

    assert_includes html, 'link-grid-title">Dylan'
    assert_includes html, 'href="/reload"'
    assert_includes html, 'link-label">Reload'
    refute_includes html, 'target="_blank"'  # relative URL bleibt im selben Tab
  end

  def test_render_link_grid_opens_external_urls_in_new_tab
    stg = stage([], 'links' => [
                   { 'title' => 'Apps', 'items' => [{ 'label' => 'Forgejo', 'url' => 'https://apps.example.com/' }] }
                 ])
    assert_includes stg.send(:render_link_grid), 'target="_blank"'
  end

  # Ein absoluter Link auf die eigene Instanz bleibt im Tab: /monitor und
  # http://dy.lan/monitor sollen sich nicht unterschiedlich verhalten.
  def test_render_link_grid_keeps_same_host_in_tab
    stg = stage([], 'links' => [
                   { 'title' => 'Dylan',
                     'items' => [{ 'label' => 'Monitor', 'url' => 'http://dy.lan/monitor' },
                                 { 'label' => 'Fremd',   'url' => 'http://192.168.0.10:3000' },
                                 { 'label' => 'Shortcut', 'url' => 'shortcuts://run-shortcut?name=x' }] }
                 ])
    html = stg.send(:render_link_grid, nil, 'dy.lan')

    assert_equal 2, html.scan('target="_blank"').size
    refute_match %r{href="http://dy\.lan/monitor"[^>]*target}, html
    assert_match %r{href="http://192\.168\.0\.10:3000"[^>]*target="_blank"}, html
  end

  def test_render_link_grid_named_source
    stg = stage([], 'links' => {
                   'default' => [{ 'title' => 'Home', 'items' => [{ 'label' => 'A', 'url' => '/a' }] }],
                   'tools'   => [{ 'title' => 'Tools', 'items' => [{ 'label' => 'B', 'url' => '/b' }] }]
                 })

    assert_includes stg.send(:render_link_grid), 'A'
    refute_includes stg.send(:render_link_grid), 'B'
    assert_includes stg.send(:render_link_grid, 'tools'), 'B'
  end

  def test_render_link_grid_empty_when_unconfigured
    assert_includes stage([]).send(:render_link_grid), 'link-grid-empty'
  end

  # Links ändern sich nur mit der YAML — config_mtime ist der ganze ETag-Input,
  # kein Milan-Request nötig wie beim Widget-Board.
  def test_links_panel_answers_304_on_matching_etag
    stg = stage(panel_sections, 'links' => [{ 'title' => 'X', 'items' => [{ 'label' => 'A', 'url' => '/a' }] }])
    first = stg.send(:handle_panel, 'links', FakeRequest.new({}))
    etag  = first.headers['etag']
    refute_nil etag

    second = stg.send(:handle_panel, 'links', FakeRequest.new({ 'if-none-match' => etag }))
    assert_equal 304, second.status
  end
  # ── Two inboxes, one board ────────────────────────────────────────────────

  def test_board_shows_dylans_own_tiles_next_to_milans
    Dylan::Widgets.store('garage', { 'text' => 'zu' })
    sections = [{ 'title' => 'Alle', 'discover' => true }]
    _, _, html = get_widgets(stage(sections), [widget('copy', text: 'archive.zip')])
    assert_includes html, 'data-target="garage"'
    assert_includes html, 'data-target="copy"'
  end

  def test_newer_state_wins_when_both_inboxes_know_a_target
    Dylan::Widgets.store('door', { 'text' => 'from dylan' }, now: @now)
    sections = [{ 'title' => 'Alle', 'discover' => true }]
    _, _, html = get_widgets(stage(sections), [widget('door', text: 'from milan', updated_at: @now - 60)])
    assert_includes html, 'from dylan'
    refute_includes html, 'from milan'

    _, _, html = get_widgets(stage(sections), [widget('door', text: 'from milan', updated_at: @now + 60)])
    assert_includes html, 'from milan'
  end

  def test_silent_agent_is_served_from_the_kept_copy
    sections = [{ 'title' => 'Alle', 'discover' => true }]
    stg = stage(sections)
    get_widgets(stg, [widget('copy', text: 'archive.zip', ttl: 60)])

    @milan.respond(error: Dylan::Milan::UnreachableError.new('mini', 'refused'))
    response = stg.send(:handle_widgets, FakeRequest.new({}), nil)
    html = response.body.read
    assert_equal 200, response.status
    assert_includes html, 'archive.zip'
    assert_includes html, 'mini does not answer'
  end

  def test_silent_agent_is_not_asked_again_at_once
    stg = stage([{ 'title' => 'Alle', 'discover' => true }])
    @milan.respond(error: Dylan::Milan::UnreachableError.new('mini', 'refused'))
    2.times { stg.send(:handle_widgets, FakeRequest.new({}), nil) }
    assert_equal 1, @milan.calls.size
  end

  def test_silent_agent_without_a_copy_still_shows_dylans_tiles
    Dylan::Widgets.store('garage', { 'text' => 'zu' })
    stg = stage([{ 'title' => 'Alle', 'discover' => true }])
    @milan.respond(error: Dylan::Milan::UnreachableError.new('mini', 'refused'))
    html = stg.send(:handle_widgets, FakeRequest.new({}), nil).body.read
    assert_includes html, 'data-target="garage"'
    assert_includes html, 'no earlier tiles kept'
  end

  # ── JSON for other clients ─────────────────────────────────────────────

  def read_json(response)
    body = +''
    while (chunk = response.body&.read)
      body << chunk
    end
    JSON.parse(body)
  end

  def test_config_json_carries_buttons_and_agents
    sections = [{ 'title' => 'Mac',
                  'buttons' => [{ 'id' => 'up', 'type' => 'stream', 'url' => '/mini/stream/uptime' },
                                { 'id' => 'rl', 'type' => 'action', 'url' => '/reload' }] }]
    stg  = stage(sections, 'links' => [{ 'title' => 'Netz', 'items' => [] }])
    resp = stg.send(:handle_config_json, FakeRequest.new({}))
    data = read_json(resp)

    assert_equal 200, resp.status
    assert_includes resp.headers['content-type'], 'application/json'
    assert_equal '/stage', data['prefix']
    assert_equal Dylan::Milan.agents.keys.map(&:to_s).sort, data['agents'].keys.sort
    up, rl = data['sections'][0]['buttons']
    assert_equal({ 'agent' => 'mini', 'path' => '/stream/uptime' }, up['milan'])
    refute rl.key?('milan'), 'a button on Dylan itself has no direct way'
    assert_equal 'Netz', data['links'][0]['title']
  end

  def test_config_json_answers_304_for_its_etag
    stg  = stage(tile_section)
    etag = stg.send(:handle_config_json, FakeRequest.new({})).headers['etag']
    resp = stg.send(:handle_config_json, FakeRequest.new({ 'if-none-match' => etag }))
    assert_equal 304, resp.status
  end

  def test_board_json_matches_the_board
    sections = tile_section + [{ 'title' => 'Sonstiges', 'discover' => true }]
    @milan.respond(body: JSON.generate([widget('copy', text: 'ok', ttl: 1, updated_at: @now - 60),
                                        widget('spontan', text: 'x')]))
    data = read_json(stage(sections).send(:handle_board_json, FakeRequest.new({})))

    assert_nil data['note']
    assert_equal %w[Läuft Sonstiges], data['sections'].map { |s| s['title'] }
    copy = data['sections'][0]['tiles'][0]
    assert_equal 'Backup', copy['label']
    assert copy['stale'], 'ttl ran out'
    assert_equal 'spontan', data['sections'][1]['tiles'][0]['target']
  end

  def test_board_json_reports_the_kept_copy
    stg = stage([{ 'title' => 'Alle', 'discover' => true }])
    @milan.respond(error: Dylan::Milan::UnreachableError.new('mini', 'refused'))
    data = read_json(stg.send(:handle_board_json, FakeRequest.new({})))
    assert_includes data['note'], 'mini does not answer'
  end

  def test_board_json_answers_304_for_its_etag
    stg  = stage(tile_section)
    @milan.respond(body: JSON.generate([widget('copy', text: 'ok')]))
    etag = stg.send(:handle_board_json, FakeRequest.new({})).headers['etag']
    resp = stg.send(:handle_board_json, FakeRequest.new({ 'if-none-match' => etag }))
    assert_equal 304, resp.status
  end
end
