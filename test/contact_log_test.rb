# frozen_string_literal: true

# ruby test/contact_log_test.rb
#
# Pins what one poll of the contact log makes of what it saw: which lines go
# into the record and when a door that stays open is announced. No network.

require 'minitest/autorun'
require 'tmpdir'

ENV['COLLECT_CONFIG'] ||= File.join(__dir__, '..', 'config', 'collect.yaml')
require_relative '../scripts/contact-log'

class ContactLogTest < Minitest::Test
  ENTRY = { 'name' => 'door', 'host' => '192.0.2.1', 'open' => 'offen', 'closed' => 'zu',
            'open_alerts' => [{ 'after_min' => 10, 'title' => 'Tor offen' },
                              { 'after_min' => 30, 'title' => 'Tor offen', 'priority' => 'high' }] }.freeze
  DEVICE = { 'rssi' => -80, 'battery' => 100 }.freeze
  T0 = Time.new(2026, 12, 12, 12, 0, 0)

  # Polls every five minutes from T0 and collects what each one produced.
  def run_polls(seen_list, state = { 'daily' => '2026-12-12' })
    seen_list.each_with_index.map do |seen, i|
      state, lines, messages = ContactLog.step(ENTRY, state, seen, seen == 'unreachable' ? nil : DEVICE, T0 + i * 300)
      [lines, messages, state]
    end
  end

  def test_first_sighting_and_daily_line
    lines, messages, state = run_polls(['closed'], {}).first
    assert_equal ['zu (Beginn der Aufzeichnung)', 'Funk -80 dBm · Batterie 100 %'], lines
    assert_empty messages
    assert_equal 'closed', state['state']
  end

  def test_only_changes_are_written
    polls = run_polls(%w[closed closed open open closed])
    assert_equal [['zu (Beginn der Aufzeichnung)'], [], ['offen'], [], ['zu']], polls.map(&:first)
  end

  def test_open_door_is_announced_once_per_mark
    polls = run_polls(%w[closed open open open open open open open open])
    titles = polls.map { |_, messages, _| messages.map { |m| [m['priority'], m['text']] } }
    assert_equal [[nil, 'offen seit 12:05 (10 min)']], titles[3]
    assert_equal [['high', 'offen seit 12:05 (30 min)']], titles[7]
    assert_equal 2, titles.flatten(1).size
    assert_includes polls[3].first, 'Meldung: offen seit 10 min'
  end

  def test_closing_ends_the_opening
    polls = run_polls(%w[open open open closed open open open])
    assert_equal [0, 0, 1, 0, 0, 0, 1], polls.map { |_, messages, _| messages.size }
    refute polls[3].last.key?('open_since')
  end

  def test_silence_does_not_close_the_door
    polls = run_polls(%w[open silent silent open])
    assert_equal 1, polls[3][1].size
    assert_equal 'offen seit 12:00 (15 min)', polls[3][1].first['text']
  end

  def test_one_missed_poll_is_not_an_outage
    polls = run_polls(%w[closed unreachable closed unreachable unreachable])
    assert_equal [], polls[1].first
    assert_equal ['Empfänger 192.0.2.1 antwortet nicht'], polls[4].first
  end
end
