# frozen_string_literal: true

# Shared by the collectors in this directory: config, log lines, tile push.
# The collectors run from cron inside the container (config/crontab), apart
# from the server process, so a value is still recorded while Dylan itself
# does not answer.

require 'yaml'
require 'json'
require 'net/http'
require 'uri'
require 'fileutils'

module Collect
  CONFIG = ENV.fetch('COLLECT_CONFIG', File.join(__dir__, '..', 'config', 'collect.yaml'))

  module_function

  def config
    @config ||= (YAML.load_file(CONFIG) || {})['collect'] || {}
  end

  # cron does not pass the container's TZ on, and the log would be in UTC.
  def local_time!
    zone = ENV['TZ'].to_s.empty? ? config['timezone'].to_s : ''
    ENV['TZ'] = zone unless zone.empty?
  end

  def log_dir
    dir = ENV['COLLECT_LOG_DIR'] || config['log_dir'] || File.join(__dir__, '..', 'data', 'log')
    FileUtils.mkdir_p(dir)
    dir
  end

  # One line per event, oldest first, local time.
  def log(name, text, at: Time.now)
    File.open(File.join(log_dir, "#{name}.log"), 'a') do |f|
      f.puts "#{at.strftime('%Y-%m-%d %H:%M')}  #{text}"
    end
  end

  def state_path(name) = File.join(log_dir, ".#{name}.state.json")

  def read_state(name)
    JSON.parse(File.read(state_path(name)))
  rescue SystemCallError, JSON::ParserError
    {}
  end

  def write_state(name, state)
    tmp = "#{state_path(name)}.tmp"
    File.write(tmp, JSON.generate(state))
    File.rename(tmp, state_path(name))
  end

  def get_json(url, timeout: 4)
    uri  = URI(url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.open_timeout = timeout
    http.read_timeout = timeout
    response = http.get(uri.request_uri)
    response.is_a?(Net::HTTPSuccess) ? JSON.parse(response.body) : nil
  rescue StandardError
    nil
  end

  # A tile that cannot be delivered is not worth failing the run: the value is
  # in the log, and the tile greys out through its ttl.
  def push_tile(target, text, **fields)
    base = config['widget_url'].to_s
    return if base.empty?

    uri  = URI("#{base.chomp('/')}/#{target}?#{URI.encode_www_form(fields)}")
    http = Net::HTTP.new(uri.host, uri.port)
    http.open_timeout = 4
    http.read_timeout = 4
    http.post(uri.request_uri, text, 'Content-Type' => 'text/plain; charset=utf-8')
  rescue StandardError => e
    warn "collect: tile #{target}: #{e.message}"
  end
end

Collect.local_time!
