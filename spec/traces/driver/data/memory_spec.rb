# frozen_string_literal: true

RSpec.describe Trifle::Traces::Driver::Data::Memory do
  it_behaves_like 'a data driver' do
    let(:driver) { described_class.new }
  end

  it 'serves sizes and ranges through the Trifle::Traces helpers' do
    config = Trifle::Traces::Configuration.new
    config.data_driver = described_class.new
    record = Struct.new(:reference).new('ref-1')
    config.data_driver.write_artifact(record, name: 'a.bin', payload: '0123456789')

    expect(Trifle::Traces.artifact_size(record, 'a.bin', config: config)).to eq(10)
    expect(Trifle::Traces.artifact_size(record, 'missing.bin', config: config)).to be_nil
    expect(Trifle::Traces.read_artifact_range(record, 'a.bin', 3, 6, config: config)).to eq('3456')
  end
end
