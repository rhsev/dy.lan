#!/usr/bin/env ruby
# frozen_string_literal: true

# Contact log — writes down when a door or window contact changed, and says
# so when it stays open.
#
# Asks the Shelly device that receives the sensor, every five minutes from
# cron, and appends a line to data/log/<name>.log when what it sees differs
# from the last line: open, closed, the sensor fell silent, the device stopped
# answering. Once a day it adds radio strength and battery. The time of a
# line is the time of the poll, so a change is dated up to five minutes late.
#
# This is the record, independent of any push: the tile on the board comes
# from the device itself, and it can be lost. Only the magnet contact is
# read. A tilt value, where a sensor has one, is not used.
#
# A contact that stays open can send ntfy messages, each once per opening
# (`open_alerts` in the config). "Open since" counts from the poll that first
# saw it open, so a message comes up to one poll interval after its mark.
# Closing sends nothing: the topic is the list of times the door stood open.
#
# Config: config/collect.yaml, `contacts` and `ntfy`.

require_relative 'collect_common'

# Seconds without a packet. A Shelly BLU Door/Window sends a heartbeat about
# every 5 minutes and a receiver at the edge of its range misses some, so the
# limit is six heartbeats. An entry may set its own with `silent_after`.
SILENT_AFTER   = 1800
FAILS_REQUIRED = 2    # polls in a row before "does not answer" counts

module ContactLog
  module_function

  def observe(entry, now: Time.now.to_i)
    base    = "http://#{entry['host']}/rpc"
    contact = Collect.get_json("#{base}/BTHomeSensor.GetStatus?id=#{entry['contact']}")
    device  = Collect.get_json("#{base}/BTHomeDevice.GetStatus?id=#{entry['device']}")
    return ['unreachable', nil] unless contact && device && contact.key?('value')

    heard = [contact['last_updated_ts'].to_i, device['last_updated_ts'].to_i].max
    return ['silent', device] if now - heard > (entry['silent_after'] || SILENT_AFTER).to_i

    [contact['value'] ? 'open' : 'closed', device]
  end

  def words(entry)
    { 'open'        => entry['open'] || 'open',
      'closed'      => entry['closed'] || 'closed',
      'silent'      => 'Sensor meldet sich nicht',
      'unreachable' => "Empfänger #{entry['host']} antwortet nicht" }
  end

  # One poll: the old state and what was seen in, the new state, the log
  # lines and the messages out. No clock and no network in here.
  def step(entry, state, seen, device, now)
    state = state.dup
    lines = []
    messages = []

    # One missed poll is not an outage: keep the old verdict, count the miss.
    if seen == 'unreachable'
      state['fails'] = state['fails'].to_i + 1
      seen = state['state'] if state['fails'] < FAILS_REQUIRED && state['state']
    else
      state['fails'] = 0
    end

    if seen != state['state']
      note = state['state'] ? '' : ' (Beginn der Aufzeichnung)'
      lines << "#{words(entry)[seen]}#{note}"
      state['state'] = seen
    end

    # Open since the first poll that saw it. Only a closed contact ends an
    # opening: a sensor that falls silent while open has not closed the door.
    case seen
    when 'closed'
      state.delete('open_since')
      state.delete('alerted')
    when 'open'
      state['open_since'] ||= now.to_i
      minutes = (now.to_i - state['open_since']) / 60
      (entry['open_alerts'] || []).each_with_index do |alert, index|
        next if index < state['alerted'].to_i || minutes < alert['after_min'].to_i

        since = Time.at(state['open_since']).strftime('%H:%M')
        messages << alert.merge('text' => "#{words(entry)['open']} seit #{since} (#{minutes} min)")
        lines << "Meldung: #{words(entry)['open']} seit #{minutes} min"
        state['alerted'] = index + 1
      end
    end

    today = now.strftime('%Y-%m-%d')
    if device && state['daily'] != today
      lines << "Funk #{device['rssi']} dBm · Batterie #{device['battery']} %"
      state['daily'] = today
    end

    [state, lines, messages]
  end

  def notify(entry, message)
    ntfy  = Collect.config['ntfy'] || {}
    topic = entry['ntfy_topic'] || ntfy['topic']
    return if ntfy['url'].to_s.empty? || topic.to_s.empty?

    uri  = URI("#{ntfy['url'].chomp('/')}/#{topic}")
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl      = (uri.scheme == 'https')
    http.open_timeout = 5
    http.read_timeout = 5
    request = Net::HTTP::Post.new(uri.path)
    request['Content-Type'] = 'text/plain; charset=utf-8'
    request['Title']    = message['title'] || entry['name']
    request['Priority'] = message['priority'].to_s unless message['priority'].to_s.empty?
    request['Tags']     = message['tags'].to_s     unless message['tags'].to_s.empty?
    request.body = message['text']
    http.request(request)
  rescue StandardError => e
    warn "contact-log: ntfy: #{e.message}"
  end

  def run
    (Collect.config['contacts'] || []).each do |entry|
      name = entry['name'].to_s
      next if name.empty?

      seen, device = observe(entry)
      state, lines, messages = step(entry, Collect.read_state(name), seen, device, Time.now)
      lines.each { |line| Collect.log(name, line) }
      Collect.write_state(name, state)   # before sending: a message is never repeated
      messages.each { |message| notify(entry, message) }
    end
  end
end

ContactLog.run if $PROGRAM_NAME == __FILE__
