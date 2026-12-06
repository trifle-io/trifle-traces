# frozen_string_literal: true

RSpec.describe 'Trace recording error modes' do
  let(:config) { Trifle::Traces.default }
  let(:index) { Trifle::Traces::Driver::Index::Memory.new }
  let(:data) { Trifle::Traces::Driver::Data::Memory.new }

  before do
    config.index_driver = index
    config.data_driver = data
    config.bump_every = 0
  end

  def new_tracer(**options)
    Trifle::Traces::Tracer::Hash.new(key: 'jobs/import', config: config, **options)
  end

  it 'uses the existing handler by default and validates explicit modes' do
    expect(config.error_mode).to be_nil
    expect { config.error_mode = :passthrough }.to raise_error(ArgumentError, /error_mode/)
    config.error_mode = :log
    config.error_mode = nil
    expect(config.error_mode).to be_nil
  end

  it 'logs a failed bump once, bypasses the old handler, and retries pending entries' do
    config.error_mode = :log
    config.error_handler = ->(*) { raise 'custom handler was called' }
    tracer = new_tracer
    callback = double('bump callback')
    config.on(:bump) { callback.call }
    expect(callback).to receive(:call).once
    allow(data).to receive(:write_part).and_raise('storage down')

    expect { tracer.trace('first') }.to output(
      "Trifle::Traces bump persistence failed: RuntimeError: storage down\n"
    ).to_stderr

    allow(data).to receive(:write_part).and_call_original
    tracer.trace('second')
    tracer.wrapup
    record = index.find(tracer.reference)
    expect(data.read(record).map { |entry| entry[:message] }).to end_with('first', 'second')
  end

  it 'raises bump failures in strict mode and keeps the tracer usable for a retry' do
    config.error_mode = :raise
    config.error_handler = ->(*) {}
    tracer = new_tracer
    allow(data).to receive(:write_part).and_raise(IOError, 'storage down')

    expect { tracer.trace('working') { :done } }.to raise_error(IOError, 'storage down')
    expect(tracer.level).to eq(0)

    allow(data).to receive(:write_part).and_call_original
    tracer.wrapup
    expect(index.find(tracer.reference).length).to eq(4)
  end

  it 'preserves the application exception when block completion also fails' do
    config.error_mode = :raise
    tracer = new_tracer
    allow(data).to receive(:write_part).and_raise('storage down')
    application_error = ArgumentError.new('job failed')

    expect do
      tracer.trace('working') { raise application_error }
    end.to raise_error(ArgumentError) { |error| expect(error).to equal(application_error) }
    expect(tracer.level).to eq(0)
  end

  it 'disables the tracer after failed dispatcher startup in suppress mode' do
    config.error_mode = :suppress
    config.context = ->(_tracer) { raise 'context unavailable' }
    expect(index).not_to receive(:create)
    calls = 0

    expect do
      tracer = new_tracer
      expect(tracer.trace_record).to be_nil
      expect(tracer.trace('working') { calls += 1; :done }).to eq(:done)
      tracer.wrapup
    end.not_to output.to_stderr
    expect(calls).to eq(1)
  end

  it 'continues after a failed callback or entry capture' do
    config.error_mode = :log
    config.on(:liftoff) { raise 'callback down' }
    callback = double('liftoff callback')
    config.on(:liftoff) { callback.call }
    expect(callback).to receive(:call).once
    tracer = nil
    expect { tracer = new_tracer }.to output(/liftoff callback failed.*callback down/).to_stderr

    bad_message = double('bad message')
    allow(bad_message).to receive(:to_s).and_raise('message failed')
    expect do
      expect(tracer.trace(bad_message) { :done }).to eq(:done)
    end.to output("Trifle::Traces trace failed: RuntimeError: message failed\n").to_stderr
    expect(tracer.level).to eq(0)
    expect do
      expect(tracer.artifact('missing', '/dev/null/missing')).to be_nil
    end.to output(/artifact failed/).to_stderr
    tracer.wrapup
  end

  it 'preserves artifact sources and closes after a suppressed final write failure' do
    config.error_mode = :suppress
    tracer = new_tracer(mode: :deferred)
    expect(index).to receive(:create).once.and_raise('storage down')
    callback = double('wrapup callback')
    config.on(:wrapup) { callback.call }
    expect(callback).not_to receive(:call)

    Dir.mktmpdir do |dir|
      path = File.join(dir, 'report')
      File.write(path, 'report')
      tracer.artifact('report', path)
      expect { 2.times { tracer.wrapup } }.not_to output.to_stderr
      expect(File.read(path)).to eq('report')
    end
  end

  it 'does not duplicate final writes when a strict wrapup callback raises' do
    config.error_mode = :raise
    config.on(:wrapup) { raise 'callback down' }
    tracer = new_tracer(mode: :deferred)
    expect(index).to receive(:create).once.and_call_original

    expect { tracer.wrapup }.to raise_error('callback down')
    expect(tracer.wrapup).to be_nil
    expect(index.find(tracer.reference).state).to eq(:success)
  end

  it 'preserves explicit query failures in suppress mode' do
    config.error_mode = :suppress
    allow(index).to receive(:find).and_raise('index down')

    expect { Trifle::Traces.find('unavailable') }.to raise_error('index down')
  end

  it 'lets Sidekiq jobs finish after liftoff fails and restores the prior tracer' do
    config.error_mode = :suppress
    previous = new_tracer(mode: :deferred)
    Trifle::Traces.tracer = previous
    allow(index).to receive(:create).and_raise('storage down')

    result = Trifle::Traces::Middleware::Sidekiq.new.call(Object.new, { 'tracer_key' => 'job' }, 'queue') do
      expect(Trifle::Traces.tracer.trace_record).to be_nil
      Trifle::Traces.trace('work') { :done }
    end

    expect(result).to eq(:done)
    expect(Trifle::Traces.tracer).to equal(previous)
  end

  it 'lets a controller error escape when strict final persistence also fails' do
    config.error_mode = :raise
    config.default_mode = :deferred
    allow(index).to receive(:create).and_raise('storage down')
    controller = Class.new do
      include Trifle::Traces::Middleware::RailsController

      def params
        { controller: 'orders', action: 'show' }
      end
    end.new

    expect do
      controller.with_trifle_traces { raise ArgumentError, 'request failed' }
    end.to raise_error(ArgumentError, 'request failed')
    expect(Trifle::Traces.tracer).to be_nil
  end
end
