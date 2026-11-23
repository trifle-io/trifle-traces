# frozen_string_literal: true

module Trifle
  module Traces
    module Driver
      module Data
        # In-process payload storage for tests and development.
        class Memory
          attr_reader :parts, :artifacts

          def initialize
            @parts = ::Hash.new { |hash, key| hash[key] = {} }
            @artifacts = ::Hash.new { |hash, key| hash[key] = {} }
          end

          def description
            self.class.name
          end

          def generate_bucket_name
            nil
          end

          def write_part(record, part:, entries:)
            @parts[record.reference][part] = entries.map(&:dup)
          end

          def write_artifact(record, name:, payload: nil, path: nil)
            @artifacts[record.reference][name] = payload || ::File.binread(path)
            name
          end

          def read_part(record, part:)
            @parts[record.reference].fetch(part).map(&:dup)
          end

          def read(record)
            (1..record.parts.to_i).flat_map { |part| read_part(record, part: part) }
          end

          def read_artifact(record, name:)
            @artifacts[record.reference].fetch(name)
          end

          # Stored size in bytes, or nil when the artifact does not exist.
          def artifact_size(record, name:)
            @artifacts[record.reference][name]&.bytesize
          end

          # Stored bytes first..last (inclusive).
          def read_artifact_range(record, name:, first:, last:)
            body = @artifacts[record.reference].fetch(name).byteslice(first, last - first + 1)
            return body if body && body.bytesize == last - first + 1

            raise Trifle::Traces::Error,
                  "storage returned #{body.to_s.bytesize} bytes for bytes #{first}-#{last} of #{name.inspect}"
          end

          def delete(record)
            @parts.delete(record.reference)
            @artifacts.delete(record.reference)
          end
        end
      end
    end
  end
end
