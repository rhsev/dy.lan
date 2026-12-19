# frozen_string_literal: true

# Log Plugin — shows what the collectors wrote down.
#
#   GET /log          the logs there are
#   GET /log/<name>   the last lines of data/log/<name>.log, newest first
#   GET /log/<name>?n=500
#
# The collectors (scripts/contact-log.rb, scripts/bandwidth.rb) run from cron
# and append to plain text files; this plugin only reads them. Plain text, as
# /monitor and /probe: it sits in the Stage output box and reads in a terminal.

class LogPlugin < Dylan::Plugin
  pattern(%r{^/log(/|\?|$)})

  LOG_DIR = ENV.fetch('COLLECT_LOG_DIR', '/app/data/log')
  DEFAULT_LINES = 100
  MAX_LINES     = 5000
  TAIL_BYTES    = 512 * 1024

  def call(host, path, request)
    name = path.split('?').first.sub(%r{\A/log/?}, '')
    return Dylan::Response.text(index) if name.empty?
    return Dylan::Response.error(400, 'Invalid log name') unless name.match?(/\A[a-z0-9_-]{1,32}\z/)

    file = File.join(LOG_DIR, "#{name}.log")
    return Dylan::Response.error(404, "No log: #{name}") unless File.file?(file)

    count = query_params(request)['n'].to_i
    count = DEFAULT_LINES unless count.positive?
    lines = tail(file, [count, MAX_LINES].min)
    Dylan::Response.text("# #{name} · #{lines.size} newest of the log\n\n#{lines.reverse.join}")
  end

  private

  def index
    names = Dir.glob(File.join(LOG_DIR, '*.log')).map { |f| File.basename(f, '.log') }.sort
    names.empty? ? "No logs yet.\n" : names.map { |n| "/log/#{n}\n" }.join
  end

  # Read from the end: the files only grow.
  def tail(file, count)
    File.open(file, 'rb') do |f|
      f.seek([f.size - TAIL_BYTES, 0].max)
      f.read
    end.force_encoding('UTF-8').scrub.lines.last(count)
  end
end
