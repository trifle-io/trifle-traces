# frozen_string_literal: true

# Shared contract every data driver must satisfy. Include with:
#   it_behaves_like 'a data driver' do
#     let(:driver) { ... }
#   end
RSpec.shared_examples 'a data driver' do
  let(:record) do
    Trifle::Traces::TraceRecord.new(
      reference: Trifle::Traces::Ref.generate, key: 'jobs/import/products',
      state: :running, tags: [], meta: nil, context: {},
      duration: 0, counters: Trifle::Traces::TraceRecord.empty_counters,
      length: 0, parts: 0, first_at: Time.now, last_at: Time.now,
      retention: 3, expires_at: Time.now + (3 * 86_400),
      bucket_name: driver.generate_bucket_name
    )
  end

  let(:entries) do
    [
      { at: 1_700_000_000, message: 'Tracer has been initialized', state: :success, type: :text, level: 0 },
      { at: 1_700_000_001.123456, message: 'Doing work', state: :error, type: :head, level: 1 }
    ]
  end

  describe '#write_part and #read_part' do
    it 'round-trips entries with symbol states and types' do
      driver.write_part(record, part: 1, entries: entries)

      read = driver.read_part(record, part: 1)
      expect(read.count).to eq(2)
      expect(read.first[:message]).to eq('Tracer has been initialized')
      expect(read.first[:state]).to eq(:success)
      expect(read.first[:type]).to eq(:text)
      expect(read.last[:level]).to eq(1)
      expect(read.map { |entry| entry[:at] }).to eq(entries.map { |entry| entry[:at] })
    end
  end

  describe '#read' do
    it 'concatenates all parts in order' do
      driver.write_part(record, part: 1, entries: [entries.first])
      driver.write_part(record, part: 2, entries: [entries.last])
      record.parts = 2

      read = driver.read(record)
      expect(read.map { |e| e[:message] }).to eq(['Tracer has been initialized', 'Doing work'])
    end
  end

  describe '#write_artifact and #read_artifact' do
    it 'stores inline payloads' do
      driver.write_artifact(record, name: 'oversized.txt', payload: 'x' * 1000)

      expect(driver.read_artifact(record, name: 'oversized.txt')).to eq('x' * 1000)
    end

    it 'stores files from disk' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'report.csv')
        File.write(path, "a,b\n1,2\n")
        driver.write_artifact(record, name: 'report.csv', path: path)

        expect(driver.read_artifact(record, name: 'report.csv')).to eq("a,b\n1,2\n")
        expect(File.exist?(path)).to be(true) # direct writes leave ownership with the caller
      end
    end
  end

  describe '#artifact_size and #read_artifact_range' do
    before { driver.write_artifact(record, name: 'a.bin', payload: '0123456789') }

    it 'reports the stored size, or nil when the artifact is missing' do
      expect(driver.artifact_size(record, name: 'a.bin')).to eq(10)
      expect(driver.artifact_size(record, name: 'missing.bin')).to be_nil
    end

    it 'returns only the requested bytes' do
      expect(driver.read_artifact_range(record, name: 'a.bin', first: 0, last: 0)).to eq('0')
      expect(driver.read_artifact_range(record, name: 'a.bin', first: 3, last: 6)).to eq('3456')
      expect(driver.read_artifact_range(record, name: 'a.bin', first: 9, last: 9)).to eq('9')
    end

    it 'fails on a range reaching past the end instead of returning a short read' do
      expect { driver.read_artifact_range(record, name: 'a.bin', first: 8, last: 12) }
        .to raise_error(Trifle::Traces::Error)
    end
  end

  describe '#delete' do
    it 'purges parts and artifacts' do
      driver.write_part(record, part: 1, entries: entries)
      driver.write_artifact(record, name: 'a.txt', payload: 'a')
      record.parts = 1

      driver.delete(record)

      expect { driver.read_part(record, part: 1) }.to raise_error(StandardError)
    end
  end
end

# Part size limits for drivers that read payloads from storage. Include with:
#   it_behaves_like 'a size-limited data driver' do
#     let(:build) { ->(**limits) { described_class.new(..., gzip: true, **limits) } }
#   end
RSpec.shared_examples 'a size-limited data driver' do
  let(:record) do
    Trifle::Traces::TraceRecord.new(
      reference: Trifle::Traces::Ref.generate, key: 'jobs/import/limits',
      state: :running, tags: [], meta: nil, context: {},
      duration: 0, counters: Trifle::Traces::TraceRecord.empty_counters,
      length: 0, parts: 0, first_at: Time.now, last_at: Time.now,
      retention: 3, expires_at: Time.now + (3 * 86_400),
      bucket_name: build.call.generate_bucket_name
    )
  end
  let(:small) { [{ at: 1, message: 'small', state: :success, type: :text, level: 0 }] }
  # Highly compressible: a few hundred bytes stored, about 200 KB inflated.
  let(:bomb) { [{ at: 1, message: 'a' * 200_000, state: :success, type: :text, level: 0 }] }

  before do
    build.call.write_part(record, part: 1, entries: small)
    build.call.write_part(record, part: 2, entries: bomb)
  end

  it 'reads parts within the limits, and any part when no limit is set' do
    [build.call, build.call(max_part_bytes: 100_000, max_part_inflated_bytes: 1_000_000)].each do |driver|
      expect(driver.read_part(record, part: 1)).to eq(small)
      expect(driver.read_part(record, part: 2)).to eq(bomb)
    end
  end

  it 'refuses a part over the stored-size limit' do
    expect { build.call(max_part_bytes: 10).read_part(record, part: 1) }
      .to raise_error(Trifle::Traces::TooLarge)
  end

  it 'refuses a small archive that inflates past the limit' do
    driver = build.call(max_part_bytes: 100_000, max_part_inflated_bytes: 50_000)

    expect { driver.read_part(record, part: 2) }.to raise_error(Trifle::Traces::TooLarge)
  end
end
