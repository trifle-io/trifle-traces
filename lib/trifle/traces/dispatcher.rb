# frozen_string_literal: true

module Trifle
  module Traces
    # Orchestrates persistence for a single tracer through the configured
    # index and data drivers. Created at liftoff, invoked from the tracer
    # lifecycle before user callbacks.
    #
    # Modes:
    #   :live     - index entry created at liftoff, updated on bump/wrapup,
    #               data flushed as numbered parts along the way.
    #   :deferred - zero I/O until wrapup, then one part + one index insert.
    class Dispatcher # rubocop:disable Metrics/ClassLength
      attr_reader :tracer, :config, :record

      def initialize(tracer:, config:)
        @tracer = tracer
        @config = config
        @started_at = monotonic_now
        @pending = []
        @pending_artifacts = []
        @artifact_sources = {}
        @failed_phase = nil
        validate_capabilities!
        @record = build_record
      end

      def reference
        record.reference
      end

      def finalized?
        @finalized
      end

      def liftoff
        return unless persistence? && live?

        drain
        write_part
        index_driver.create(record)
        true
      rescue StandardError => e
        handle_error(e, :liftoff)
      end

      def bump
        return unless persistence? && live?

        drain
        return if pending_empty? && !@index_update_pending

        write_part unless pending_empty?
        @index_update_pending = true
        index_driver.update(record)
        @index_update_pending = false
        true
      rescue StandardError => e
        handle_error(e, :bump)
      end

      def wrapup
        persist_final_record
        @finalized = true
        finish_wrapup
        true
      rescue StandardError => e
        handle_error(e, :wrapup)
      end

      private

      def persist_final_record
        return ignore_wrapup if tracer.ignore
        return unless persistence? || config.stats_config

        finalize_record
        persistence? ? persist_wrapup : record.length = tracer.data.length
      end

      def finish_wrapup
        cleanup_artifacts if persistence? && (!tracer.ignore || live?)
        track_stats unless tracer.ignore
      end

      def persist_wrapup
        drain
        write_part unless pending_empty?
        live? ? index_driver.update(record) : index_driver.create(record)
      end

      def pending_empty?
        @pending.empty? && @pending_artifacts.empty?
      end

      def track_stats
        return unless config.stats_config
        return if @stats_attempted

        @stats_attempted = true
        Stats.track(record, config.stats_config, trace_config: config)
      end

      def index_driver
        config.index_driver
      end

      def data_driver
        config.data_driver
      end

      def live?
        tracer.mode == :live
      end

      def persistence?
        config.persistence?
      end

      def validate_capabilities!
        return unless persistence? && tracer.mode == :live
        return if index_driver.capabilities[:update]

        raise Trifle::Traces::Error,
              "#{index_driver.class} does not support update; " \
              'use mode: :deferred for tracers persisted through it'
      end

      def build_record # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
        now = Time.now
        retention = config.retention_for(tracer)
        TraceRecord.new(
          reference: tracer.reference || index_driver.generate_reference,
          key: tracer.key, state: tracer.state,
          tags: tracer.tags.dup, meta: tracer.meta,
          context: config.context_for(tracer),
          duration: 0, counters: TraceRecord.empty_counters,
          length: 0, parts: 0, first_at: now, last_at: now,
          retention: retention, expires_at: now + (retention * 86_400),
          bucket_name: data_driver.generate_bucket_name
        )
      end

      # Moves accumulated tracer data into the dispatcher-held buffer.
      # Entries survive write failures: they stay in @pending until a
      # write_part call succeeds, so a transient storage error degrades
      # into fewer/larger parts instead of losing data.
      def drain
        @pending.concat(tracer.pop_all_data)
        @pending_artifacts.concat(tracer.pop_all_artifacts)
      end

      def write_part
        part = record.parts + 1
        offload_pending!
        upload_artifacts
        data_driver.write_part(record, part: part, entries: @pending)
        record.length += @pending.count
        accumulate_counters(@pending)
        record.parts = part
        sync_record
        @pending = []
      end

      def upload_artifacts
        until @pending_artifacts.empty?
          artifact = @pending_artifacts.first
          data_driver.write_artifact(record, name: artifact[:name], path: artifact[:path])
          path = File.expand_path(artifact[:path])
          @artifact_sources[path] = @artifact_sources.fetch(path, true) && artifact.fetch(:cleanup, true)
          @pending_artifacts.shift
        end
      end

      # Keep uploaded sources through bumps and failed wrapups so persistence
      # can retry. An explicit opt-out wins when the same file is attached twice.
      def cleanup_artifacts
        return if data_driver.is_a?(Trifle::Traces::Driver::Data::Null)

        @artifact_sources.each do |path, cleanup|
          remove_artifact_source(path) if cleanup
        end
        @artifact_sources.clear
      end

      def remove_artifact_source(path)
        File.delete(path)
      rescue Errno::ENOENT
        nil
      rescue SystemCallError => e
        return config.handle_recording_error(e, 'artifact cleanup') if config.error_mode

        warn "Trifle::Traces artifact cleanup failed for #{path}: #{e.class}: #{e.message}"
      end

      # Entries with oversized messages are stored as artifacts and
      # replaced inline with a media entry, keeping index parts small.
      # Already-offloaded entries keep their replacement if a later
      # offload raises; the failing entry retries on the next flush.
      def offload_pending!
        @pending.map! do |entry|
          message = entry[:message].to_s
          next entry if message.bytesize <= config.payload_size_limit

          name = "part_row_#{Ref.generate.downcase}.txt"
          data_driver.write_artifact(record, name: name, payload: message)
          entry.merge(message: name, type: :media, size: message.bytesize)
        end
      end

      def sync_record
        record.state = tracer.state
        record.tags = tracer.tags.uniq.compact.sort
        record.last_at = Time.now
        update_duration
      end

      def accumulate_counters(entries)
        counters = duplicate_counters
        entries.each { |entry| accumulate_entry(counters, entry) }
        record.counters = counters
      end

      def duplicate_counters
        {
          states: record.counters[:states].dup,
          types: record.counters[:types].dup,
          max_level: record.counters[:max_level]
        }
      end

      def accumulate_entry(counters, entry)
        increment_counter(counters[:states], entry[:state])
        increment_counter(counters[:types], entry[:type])
        counters[:max_level] = [counters[:max_level], entry.fetch(:level, 0).to_i].max
      end

      def increment_counter(counters, key)
        key = key&.to_sym
        counters[key] += 1 if counters.key?(key)
      end

      def update_duration
        elapsed_ms = ((monotonic_now - @started_at) * 1000).round
        record.duration = [record.duration, elapsed_ms].max
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def finalize_record
        sync_record
      end

      def ignore_wrapup
        return unless persistence? && live?

        index_driver.delete(record.reference) if index_driver.capabilities[:delete]
        begin
          data_driver.delete(record)
        rescue StandardError => e
          return config.handle_recording_error(e, 'artifact purge') if config.error_mode

          nil # best-effort purge; the index entry is already gone
        end
      end

      def handle_error(error, phase)
        unless config.error_mode
          config.error_handler.call(error, tracer, phase)
          return
        end

        config.handle_recording_error(error, "#{phase} persistence")
        false
      end
    end
  end
end
