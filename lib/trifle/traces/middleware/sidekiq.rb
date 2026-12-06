# frozen_string_literal: true

module Trifle
  module Traces
    module Middleware
      class Sidekiq
        include ::Sidekiq::ServerMiddleware if const_defined?('::Sidekiq::ServerMiddleware')
        include Lifecycle

        def call(worker, job, _queue, &perform)
          with_bound_tracer(-> { tracer_for(job: job, worker: worker) }, &perform)
        end

        def tracer_for(job:, worker: nil)
          return nil unless job['tracer_key']

          config = Traces.default
          config.record_operation('Sidekiq trace startup') do
            config.tracer_class.new(
              key: job['tracer_key'], meta: job['args'], mode: job['tracer_mode'] || worker_default_mode(worker)
            )
          end
        end

        private

        def worker_default_mode(worker)
          return unless worker.class.respond_to?(:get_sidekiq_options)

          worker.class.get_sidekiq_options['tracer_mode']
        end
      end
    end
  end
end
