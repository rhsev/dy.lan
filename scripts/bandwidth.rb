#!/usr/bin/env ruby
# frozen_string_literal: true

# Bandwidth — measures the internet line from here and keeps a record.
#
# Download and upload run one after the other, each as several parallel
# transfers against speed.cloudflare.com, because a single stream does not
# fill a fast line. The rate is the bytes of all transfers over the time of
# the slowest. A full measurement moves about 400 MB down and 200 MB up.
#
# Cron calls this hourly (config/crontab); the script decides by the age of
# the last result whether it is due: every `every_h` hours, and every
# `retry_h` hours while the last result was below a minimum, so that a
# recovery shows within the hour. A failed measurement is logged and not
# kept, so the next call tries again.
#
#   data/log/bandwidth.log   one line per measurement
#   tile `bandwidth`         the last result, greys out when measuring stops
#
# Config: config/collect.yaml, `bandwidth`. `--now` measures regardless.

require_relative 'collect_common'
require 'open3'
require 'tempfile'

HOST       = 'https://speed.cloudflare.com'
STREAMS    = 8
DOWN_BYTES = 50_000_000  # per stream; the server refuses 100 MB
UP_BYTES   = 25_000_000
MAX_TIME   = 20          # seconds per transfer; a slow line is cut off here

# Without a `bandwidth` section nothing is measured on schedule: a measurement
# moves about 600 MB, and the cron line runs in every install.
exit 0 unless Collect.config['bandwidth'] || ARGV.include?('--now')

cfg = Collect.config['bandwidth'] || {}
down_min = cfg.fetch('down_min', 200).to_f
up_min   = cfg.fetch('up_min', 100).to_f
target   = cfg.fetch('target', 'bandwidth')

# Mbit/s over all streams, nil when no stream moved anything.
def rate(args, size_field)
  format  = "%{http_code} %{#{size_field}} %{time_total}\\n"
  threads = Array.new(STREAMS) do
    Thread.new { Open3.capture2('curl', '-s', '-o', '/dev/null', '-m', MAX_TIME.to_s, '-w', format, *args).first }
  end
  rows  = threads.map { |t| t.value.split }.select { |code, _, _| code == '200' }
  bytes = rows.sum { |_, size, _| size.to_i }
  time  = rows.map { |_, _, secs| secs.to_f }.max
  return nil if rows.empty? || bytes.zero? || time.to_f <= 0

  (bytes * 8 / time / 1e6).round(1)
end

def measure
  down = rate(["#{HOST}/__down?bytes=#{DOWN_BYTES}"], 'size_download')
  up   = Tempfile.create('bwup') do |file|
    file.write("\0" * UP_BYTES)
    file.flush
    rate(['-X', 'POST', '-H', 'Content-Type: application/octet-stream',
          '--data-binary', "@#{file.path}", "#{HOST}/__up"], 'size_upload')
  end
  down && up ? { 'at' => Time.now.to_i, 'down' => down, 'up' => up } : nil
end

last  = Collect.read_state('bandwidth')
slow  = last['at'] && (last['down'].to_f < down_min || last['up'].to_f < up_min)
every = (slow ? cfg.fetch('retry_h', 1) : cfg.fetch('every_h', 12)).to_f
due   = last['at'].nil? || Time.now.to_i - last['at'].to_i > every * 3600 - 300
exit 0 unless due || ARGV.include?('--now')

result = measure
unless result
  Collect.log('bandwidth', 'Messung gescheitert')
  exit 1
end

Collect.write_state('bandwidth', result)
Collect.log('bandwidth', format('%7.1f down  %7.1f up  Mbit/s', result['down'], result['up']))

low = []
low << "Download #{result['down']} (unter #{down_min.round})" if result['down'] < down_min
low << "Upload #{result['up']} (unter #{up_min.round})"       if result['up'] < up_min
text = low.empty? ? "#{result['down'].round} ↓ #{result['up'].round} ↑ Mbit/s" : "#{low.join(', ')} Mbit/s"

# Two missed regular measurements grey the tile out.
Collect.push_tile(target, text,
                  title: cfg.fetch('title', 'Bandwidth'),
                  icon:  low.empty? ? 'check' : 'warn',
                  color: low.empty? ? '#A3BE8C' : '#EBCB8B',
                  ttl:   (cfg.fetch('every_h', 12).to_f * 2 * 3600 + 1800).to_i)
