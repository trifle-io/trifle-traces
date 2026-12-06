# frozen_string_literal: true

module Trifle
  module Traces
    module Middleware
      class Rack
        include Lifecycle

        def initialize(app)
          @app = app
        end

        def call(env)
          previous = Traces.tracer
          with_tracer_wrapup { @app.call(env) }
        ensure
          Traces.tracer = previous
        end
      end
    end
  end
end
