# frozen_string_literal: true

module Trifle
  module Traces
    module Tracer
      class Hash # rubocop:disable Metrics/ClassLength
        attr_accessor :key, :meta, :data, :tags, :artifacts, :state, :ignore, :reference, :level, :mode

        def initialize(key:, reference: nil, meta: nil, mode: nil, config: nil)
          @key = key
          @meta = meta
          @config = config
          @mode = (mode || self.config.default_mode).to_sym
          @reference = reference
          set_defaults!

          initialize_trace
        end

        def set_defaults!
          @tags = []
          @data = []
          @artifacts = []
          @artifact_queue = []
          @state = :running
          @ignore = false
          @result_prefix = "\u21B3 "
          @block_begin_suffix = " \u21B4"
          @block_end_suffix = " \u21B5"
          @level = 0
        end

        def pop_all_data
          @data.pop(@data.count)
        end

        def pop_all_artifacts
          @artifact_queue.pop(@artifact_queue.count)
        end

        def config
          @config || Trifle::Traces.default
        end

        def result_serializer
          @result_serializer ||= config.serializer_class.new
        end

        def keys
          parts = key.split('/')
          parts.count.times.map { |i| parts[0..i].join('/') }
        end

        def trace(message, state: :success, head: false, &block)
          return block&.call if recording_stopped?

          captured = capture_message(message, state, head, block)
          return block&.call unless captured
          return trace_block(captured, state, &block) if block

          bump
          nil
        end

        def dump_message(message, type:, state:)
          @data << { at: now, message: message, state: state, type: type, level: level }
        end

        def dump_result(result)
          @data << {
            at: now, message: "#{@result_prefix}#{sanitize_result(result)}",
            state: :success, type: :raw, level: level
          }
        end

        def sanitize_result(result)
          result_serializer.sanitize(result)
        rescue StandardError
          Trifle::Traces::Serializer::Inspect.new.sanitize(result)
        end

        def increase
          @level += 1
        end

        def decrease
          @level -= 1
        end

        def now
          Time.now.to_f
        end

        def tag(tag)
          return if recording_stopped?
          return unless config.record_operation(:tag) { @tags << tag }

          bump
          tag
        end

        def artifact(name, path, cleanup: true)
          return if recording_stopped?

          captured = config.record_operation(:artifact) do
            @data << { at: now, message: name, state: :success, type: :media, size: File.size(path) }
            @artifacts << path
            @artifact_queue << { name: name, path: path, cleanup: cleanup }
          end
          return unless captured

          bump
          path
        end

        def fail!
          return if recording_stopped?

          @state = :error
        end

        def warn!
          return if recording_stopped?

          @state = :warning
        end

        def success!
          return if recording_stopped?

          @state = :success
        end

        def success?
          @state == :success
        end

        def running?
          @state == :running
        end

        def ignore!
          return if recording_stopped?

          @ignore = true
        end

        def liftoff
          @dispatcher = config.record_operation('dispatcher startup') { config.dispatcher_for(self) }
          return disable_recording unless @dispatcher
          return if mode == :deferred

          @bumped_at = config.record_operation('bump scheduling') { now }
          return disable_recording unless @bumped_at

          return disable_recording if @dispatcher.liftoff == false

          config.on_liftoff(self)
        end

        def bump
          return if recording_stopped? || mode == :deferred
          return unless config.record_operation('bump scheduling') { schedule_bump }

          return if @dispatcher.bump == false

          config.on_bump(self)
        end

        def wrapup
          return if recording_stopped?

          success! if running?
          persisted = @dispatcher.wrapup
          return config.on_wrapup(self) unless config.error_mode

          @closed = true
          config.on_wrapup(self) if persisted
        ensure
          close_finalized_trace
        end

        def trace_record
          @dispatcher&.record
        end

        private

        def initialize_trace
          captured = config.record_operation('trace startup') do
            trace("Tracer has been initialized for #{key}")
            true
          end
          return disable_recording unless captured

          liftoff
          @reference = @dispatcher&.reference if @reference.nil?
        end

        def close_finalized_trace
          @closed = true if config.error_mode && @dispatcher&.finalized?
        end

        def recording_stopped?
          @disabled || @closed
        end

        def disable_recording
          @disabled = true
          @dispatcher = nil
          @data = []
        end

        def schedule_bump
          return unless @bumped_at && @bumped_at <= now - config.bump_every

          @bumped_at = now
        end

        def capture_message(message, state, head, block)
          config.record_operation(:trace) do
            text = message.to_s
            dump_message("#{text}#{@block_begin_suffix if block}", type: head ? :head : :text, state: state)
            text
          end
        end

        def trace_block(message, state)
          increase
          begin
            result = yield
          rescue Exception => e # rubocop:disable Lint/RescueException
            raise
          ensure
            finish_block(message, state, result, e)
          end
          result
        end

        def finish_block(message, state, result, application_error)
          decrease
          config.record_operation(:trace) do
            dump_message("#{message}#{@block_end_suffix}", type: :text, state: application_error ? :error : state)
            dump_result(result)
          end
          bump
        rescue StandardError
          raise unless application_error
        end
      end
    end
  end
end
