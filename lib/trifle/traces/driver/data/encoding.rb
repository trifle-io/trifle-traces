# frozen_string_literal: true

require 'json'
require 'zlib'
require 'stringio'

module Trifle
  module Traces
    module Driver
      module Data
        # Shared payload (de)serialization for data drivers.
        module Encoding
          def pack_entries(entries)
            body = JSON.generate(entries)
            gzip? ? gzip(body) : body
          end

          def unpack_entries(body)
            body = gunzip(body) if gzip?
            JSON.parse(body, symbolize_names: true).map do |entry|
              entry[:state] = entry[:state]&.to_sym
              entry[:type] = entry[:type]&.to_sym
              entry
            end
          end

          def part_name(part)
            "data_#{part}.json#{'.gz' if gzip?}"
          end

          def gzip?
            @gzip == true
          end

          def gzip(body)
            io = StringIO.new
            writer = Zlib::GzipWriter.new(io)
            writer.write(body)
            writer.close
            io.string
          end

          # Inflates in bounded steps when a limit is set, so a small archive
          # cannot expand without limit.
          def gunzip(body)
            reader = Zlib::GzipReader.new(StringIO.new(body))
            @max_part_inflated_bytes ? bounded_read(reader, @max_part_inflated_bytes) : reader.read
          ensure
            reader&.close
          end

          def bounded_read(reader, limit)
            inflated = +''
            while (chunk = reader.read(65_536))
              inflated << chunk
              next unless inflated.bytesize > limit

              raise Trifle::Traces::TooLarge, "trace part inflates beyond the #{limit} byte limit"
            end
            inflated
          end

          def check_part_size!(size)
            return unless @max_part_bytes && size > @max_part_bytes

            raise Trifle::Traces::TooLarge,
                  "trace part is #{size} bytes, over the #{@max_part_bytes} byte limit"
          end

          # Storage must return exactly the bytes that were asked for.
          def exact!(body, name, first, last)
            return body if body && body.bytesize == last - first + 1

            raise Trifle::Traces::Error,
                  "storage returned #{body.to_s.bytesize} bytes for bytes #{first}-#{last} of #{name.inspect}"
          end
        end
      end
    end
  end
end
