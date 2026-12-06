# frozen_string_literal: true

module Trifle
  module Traces
    module Middleware
      module Lifecycle
        private

        def with_bound_tracer(start, &action)
          previous = Traces.tracer
          Traces.tracer = start.call
          with_tracer_wrapup(&action)
        ensure
          Traces.tracer = previous
        end

        def with_tracer_wrapup
          yield
        rescue Exception => e # rubocop:disable Lint/RescueException
          record_application_failure(e) if e.is_a?(StandardError)
          raise
        ensure
          wrapup_tracer(e)
        end

        def record_application_failure(error)
          Traces.trace("Exception: #{error}", state: :error)
          Traces.fail!
        rescue StandardError
          nil
        end

        def wrapup_tracer(application_error)
          Traces.tracer&.wrapup
        rescue StandardError
          raise unless application_error
        end
      end
    end
  end
end
