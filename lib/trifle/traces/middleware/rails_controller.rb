# frozen_string_literal: true

module Trifle
  module Traces
    module Middleware
      module RailsController
        def self.included(base)
          base.extend ClassMethods
          base.include InstanceMethods
        end

        module ClassMethods
          def with_trifle_traces(options = {})
            around_action :with_trifle_traces, options
          end
        end

        module InstanceMethods
          include Lifecycle

          def with_trifle_traces(&action)
            with_bound_tracer(method(:build_trifle_tracer), &action)
          end

          def trace_key
            "#{params[:controller]}/#{params[:action]}"
          end

          def trace_meta
            [params[:id]].compact
          end

          def trace_mode
            nil # defaults to config.default_mode; override per controller
          end

          private

          def build_trifle_tracer
            config = Traces.default
            config.record_operation('controller trace startup') do
              config.tracer_class.new(key: trace_key, meta: trace_meta, mode: trace_mode)
            end
          end
        end
      end
    end
  end
end
