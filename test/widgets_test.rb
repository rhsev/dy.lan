# frozen_string_literal: true

# ruby test/widgets_test.rb
#
# Pins Dylan's widget inbox: what a push may look like, what ends up on disk,
# and that an urgent push is announced once. No HTTP server involved.

require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'async'
require_relative '../lib/plugin'
require_relative '../lib/response'
require_relative '../lib/milan'
require_relative '../lib/widgets'
require_relative '../plugins/core/54-widgets'

# Config and the two urgent ways from the test.
class TestWidgets < WidgetsPlugin
  attr_reader :tickered, :notified

  def initialize(config = {})
    super()
    @test_config = config
    @tickered    = []
    @notified    = []
  end

  def config = @test_config
  def ticker(cfg, text) = (@tickered << text if cfg)
  def ntfy(cfg, text)   = (@notified << text if cfg)
end

WidgetRequest = Struct.new(:method, :headers, :body) do
  def read = body
end

class WidgetsTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir('dylan-widgets')
    Dylan::Widgets.dir = @dir
    @plugin = TestWidgets.new
  end

  def teardown
    Dylan::Widgets.dir = nil
    FileUtils.remove_entry(@dir)
  end

  def call(path, method: 'GET', body: nil, type: nil, plugin: @plugin)
    headers  = type ? { 'content-type' => type } : {}
    response = plugin.call('dy.lan', path, WidgetRequest.new(method, headers, body))
    [response.status, response.body&.read.to_s]
  end

  def stored(target) = JSON.parse(File.read(File.join(@dir, "#{target}.json")))

  def test_plain_body_with_query
    status, text = call('/widget/garage?title=Garagentor&icon=check&color=%23A3BE8C&ttl=900&sort=2',
                        method: 'POST', body: "zu seit 10:41\n")
    assert_equal [200, 'ok: garage'], [status, text]
    assert_equal({ 'text' => 'zu seit 10:41', 'title' => 'Garagentor', 'icon' => 'check',
                   'color' => '#A3BE8C', 'ttl' => 900, 'sort' => 2, 'target' => 'garage' },
                 stored('garage').except('updated_at'))
    assert_in_delta Time.now.to_i, stored('garage')['updated_at'], 2
  end

  def test_json_body_by_header_and_by_shape
    call('/widget/a', method: 'POST', type: 'application/json', body: '{"text":"x","progress":150,"ttl":-5}')
    assert_equal 100, stored('a')['progress']
    refute stored('a').key?('ttl')

    call('/widget/b', method: 'PUT', body: ' {"text":"y","urgent":true} ')
    assert_equal 'y', stored('b')['text']
    assert_equal true, stored('b')['urgent']
  end

  def test_query_overrides_json_and_keeps_zero_progress
    call('/widget/a?progress=0&text=from+query', method: 'POST', body: '{"text":"from body","progress":40}')
    assert_equal 0, stored('a')['progress']
    assert_equal 'from query', stored('a')['text']
  end

  def test_unparseable_numbers_do_not_lose_the_tile
    status, = call('/widget/a?progress=abc&ttl=x', method: 'POST', body: 'still here')
    assert_equal 200, status
    assert_equal 'still here', stored('a')['text']
    refute stored('a').key?('progress')
  end

  def test_rejects_bad_target_bad_json_and_oversized_body
    assert_equal 400, call('/widget/Bad.Name', method: 'POST', body: 'x').first
    assert_equal 400, call("/widget/#{'a' * 33}", method: 'POST', body: 'x').first
    assert_equal 400, call('/widget/a', method: 'POST', type: 'application/json', body: '{nope').first
    assert_equal 400, call('/widget/a', method: 'POST', body: 'x' * (64 * 1024 + 1)).first
    assert_empty Dir.children(@dir)
  end

  def test_get_on_a_target_is_refused
    assert_equal 405, call('/widget/a').first
  end

  def test_clear_and_delete
    call('/widget/a', method: 'POST', body: 'x')
    call('/widget/b', method: 'POST', body: 'y')
    assert_equal [200, 'cleared: a'], call('/widget/a/clear')
    assert_equal [200, 'cleared: b'], call('/widget/b', method: 'DELETE')
    assert_equal [200, 'cleared: b'], call('/widget/b', method: 'DELETE')
    assert_equal '[]', call('/widgets').last
  end

  def test_list_is_sorted_and_survives_a_broken_file
    call('/widget/zeta?sort=1', method: 'POST', body: 'z')
    call('/widget/alpha?sort=5', method: 'POST', body: 'a')
    call('/widget/beta', method: 'POST', body: 'b')
    File.write(File.join(@dir, 'broken.json'), '{half')
    list = JSON.parse(call('/widgets').last)
    assert_equal %w[beta zeta alpha], list.map { |w| w['target'] }
  end

  def test_list_sees_a_push_after_it_was_read_once
    call('/widgets')
    call('/widget/late', method: 'POST', body: 'x')
    assert_equal ['late'], JSON.parse(call('/widgets').last).map { |w| w['target'] }
  end

  def test_urgent_push_is_announced_once_with_its_text
    plugin = TestWidgets.new('urgent' => { 'ticker' => { 'agent' => 'mini' }, 'ntfy' => { 'url' => 'u', 'topic' => 't' } })
    call('/widget/door?urgent=1', method: 'POST', body: 'Tor offen', plugin: plugin)
    call('/widget/door', method: 'POST', body: 'Tor zu', plugin: plugin)
    call('/widget/door?urgent=1', method: 'POST', body: '  ', plugin: plugin)
    assert_equal ['Tor offen'], plugin.tickered
    assert_equal ['Tor offen'], plugin.notified
  end

  def test_urgent_without_config_only_stores
    call('/widget/door?urgent=1', method: 'POST', body: 'Tor offen')
    assert_equal true, stored('door')['urgent']
    assert_empty @plugin.tickered
  end
end
