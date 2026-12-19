# frozen_string_literal: true

require 'json'
require 'uri'
require 'fileutils'

module Dylan
  # Widget inbox: passive state tiles, kept on Dylan's own disk.
  #
  # One target is one state, not a log: a push overwrites the target's file.
  # The contract is the one of Milan's inbox (mi.lan/widgets.go), so a producer
  # only has to change the address it pushes to:
  #
  #   POST /widget/<target>?title=…&icon=…&color=…&ttl=…&sort=…&progress=…&urgent=1
  #        body: the tile's text, or one JSON object with the same fields
  #
  # The store knows nothing about HTTP and nothing about the board. The plugin
  # (plugins/core/54-widgets.rb) is the door, Stage is the reader.
  module Widgets
    TARGET_RE = /\A[a-z0-9_-]{1,32}\z/
    MAX_BODY  = 64 * 1024
    FIELDS    = %w[title text progress icon color urgent ttl sort].freeze

    class InvalidPayload < StandardError; end

    class << self
      # Overridable, so tests and a dry run outside the container get a
      # directory of their own.
      def dir
        @dir || ENV['DYLAN_WIDGETS_DIR'] || File.join(__dir__, '..', 'data', 'widgets')
      end

      def dir=(path)
        @dir   = path
        @cache = nil
      end

      def valid_target?(target) = TARGET_RE.match?(target.to_s)

      # A JSON body or a plain-text body, plus query parameters. Parameters
      # that are present but unparseable are ignored: a typo in a progress
      # number should not lose the tile.
      def parse(body, content_type: '', query: '')
        body = body.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        raise InvalidPayload, "body too large (max #{MAX_BODY} bytes)" if body.bytesize > MAX_BODY

        widget = json?(body, content_type) ? from_json(body) : { 'text' => body.sub(/\n+\z/, '') }
        apply_query(widget, query)

        widget['progress'] = widget['progress'].clamp(0, 100) if widget['progress']
        widget['ttl']      = 0 if widget['ttl'].to_i.negative?
        # Empty fields are left out, as Milan does. Progress stays: 0 % is not
        # "absent".
        widget.reject do |key, value|
          value.nil? || value == '' || value == false || (value == 0 && key != 'progress')
        end
      end

      # Writes the state and returns it as stored. Temp file plus rename: a
      # reader never sees half a file, and the rename changes the directory's
      # mtime, which is what `all` watches.
      def store(target, widget, now: Time.now.to_i)
        record = widget.merge('target' => target, 'updated_at' => now)
        FileUtils.mkdir_p(dir)
        tmp = File.join(dir, ".#{target}.#{Process.pid}.tmp")
        File.write(tmp, JSON.generate(record))
        File.rename(tmp, path(target))
        @cache = nil
        record
      end

      def clear(target)
        File.delete(path(target))
        @cache = nil
        true
      rescue Errno::ENOENT
        false
      end

      # Every stored state, lowest `sort` first. The board polls this every
      # few seconds, so the directory is read again only after it changed.
      def all
        stamp = File.exist?(dir) ? File.mtime(dir) : nil
        return @cache[1] if @cache && @cache[0] == stamp

        list = stamp ? read_all : []
        @cache = [stamp, list]
        list
      end

      private

      def path(target) = File.join(dir, "#{target}.json")

      def read_all
        Dir.glob(File.join(dir, '*.json')).filter_map do |file|
          widget = JSON.parse(File.read(file, encoding: 'UTF-8'))
          next unless widget.is_a?(Hash)

          widget['target'] = File.basename(file, '.json') if widget['target'].to_s.empty?
          widget
        rescue JSON::ParserError, SystemCallError
          nil  # a hand-edited or vanished file must not take the list down
        end.sort_by { |w| [w['sort'].to_i, w['target'].to_s] }
      end

      # By content type, falling back to the shape of the body, so that
      # `curl -d @tile.json` without a header still works.
      def json?(body, content_type)
        return true if content_type.to_s.include?('json')

        trimmed = body.strip
        trimmed.start_with?('{') && trimmed.end_with?('}')
      end

      def from_json(body)
        data = JSON.parse(body)
        raise InvalidPayload, 'invalid JSON: expected an object' unless data.is_a?(Hash)

        widget = {}
        %w[title text icon color].each { |key| widget[key] = data[key].to_s if data[key] }
        %w[progress ttl sort].each     { |key| widget[key] = data[key].to_i if data[key].is_a?(Numeric) }
        widget['urgent'] = true if data['urgent'] == true
        widget
      rescue JSON::ParserError => e
        raise InvalidPayload, "invalid JSON: #{e.message}"
      end

      def apply_query(widget, query)
        params = URI.decode_www_form(query.to_s).to_h
        %w[title icon color text].each do |key|
          widget[key] = params[key] unless params[key].to_s.empty?
        end
        %w[progress ttl sort].each do |key|
          value = Integer(params[key], 10, exception: false) if params[key]
          widget[key] = value if value
        end
        widget['urgent'] = !%w[0 false].include?(params['urgent']) unless params['urgent'].to_s.empty?
      rescue ArgumentError
        nil  # a query that is not form-encoded leaves the body's fields alone
      end
    end
  end
end
