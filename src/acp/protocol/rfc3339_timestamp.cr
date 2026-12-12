require "./optional_capability"

module ACP
  module Protocol
    # :nodoc:
    module OptionalRfc3339Timestamp
      def self.from_json(pull : JSON::PullParser) : String?
        return unless value = OptionalCapabilityString.from_json(pull)
        value if valid?(value)
      end

      # Maps a four-digit year to an equivalent Gregorian year within Time's
      # range, leaving room for timezone adjustments across year boundaries.
      def self.calendar_year(year : Int32) : Int32
        400 + year % 400
      end

      # Checks calendar and leap-second placement without rewriting the input.
      def self.valid?(value : String) : Bool
        return false unless value.ascii_only?

        date = /\A([0-9]{4})-([0-9]{2})-([0-9]{2})[Tt]([01][0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9]|60)(?:\.[0-9]++)?([Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z/.match(value)
        return false unless date

        year = calendar_year(date[1].to_i)
        local_minute = Time.utc(year, date[2].to_i, date[3].to_i, date[4].to_i, date[5].to_i)
        date[6] != "60" || leap_second_position?(local_minute, date[7])
      rescue ArgumentError
        false
      end

      private def self.leap_second_position?(local_minute : Time, zone : String) : Bool
        offset = 0
        if zone.bytesize > 1
          offset = zone[1, 2].to_i * 60 + zone[4, 2].to_i
          offset = -offset if zone.starts_with?('-')
        end
        utc_minute = local_minute - offset.minutes
        utc_minute.hour == 23 && utc_minute.minute == 59 && (utc_minute + 1.minute).day == 1
      end
    end
  end
end
