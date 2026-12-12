require "socket"
require "./content_block"
require "./rfc3339_timestamp"

module ACP
  module Protocol
    # :nodoc:
    module ElicitationStringFormat
      def self.valid?(format : String?, value : String, *, v2 : Bool) : Bool
        case format
        when "email"     then mailbox?(value)
        when "uri"       then Protocol.absolute_uri_syntax?(value)
        when "date"      then calendar_date?(value)
        when "date-time" then OptionalRfc3339Timestamp.valid?(value) || (!v2 && iso8601?(value))
        else                  true
        end
      end

      # JSON Schema's email format uses the RFC 5321 Mailbox production.
      private def self.mailbox?(value : String) : Bool
        match = /\A(?:"(?:[\x20-\x21\x23-\x5b\x5d-\x7e]|\\[\x20-\x7e])*"|([^@"]+))@([^\r\n]+)\z/.match(value)
        return false unless match

        if local = match[1]?
          return false unless local.split('.').all? { |atom| atom.matches?(/\A[A-Za-z0-9!#$%&'*+\/=?^_`{|}~\-]+\z/) }
        end

        domain = match[2]
        return address_literal?(domain.byte_slice(1, domain.bytesize - 2)) if domain.starts_with?('[') && domain.ends_with?(']')

        domain.split('.').all? { |label| label.matches?(/\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\z/) }
      end

      private def self.address_literal?(literal : String) : Bool
        tag, colon, address = literal.partition(':')
        return !ipv4_octets(literal).nil? if colon.empty?

        if tag.compare("IPv6", case_insensitive: true) == 0
          return smtp_ipv6?(address)
        end

        # Validate the syntax of extension tags without consulting a registry.
        tag.matches?(/\A[A-Za-z0-9-]*[A-Za-z0-9]\z/) && address.matches?(/\A[\x21-\x5a\x5e-\x7e]+\z/)
      end

      private def self.smtp_ipv6?(address : String) : Bool
        groups = address.split(':', remove_empty: true).size
        if address.includes?('.')
          prefix, separator, tail = address.rpartition(':')
          return false if separator.empty? || !(octets = ipv4_octets(tail))

          address = prefix + separator + octets.join('.')
          groups += 1 # A dotted IPv4 suffix occupies two IPv6 groups.
        end
        return false if address.includes?("::") && groups > 6
        return false if address.includes?('%')

        Socket::IPAddress.valid_v6?(address)
      end

      private def self.ipv4_octets(address : String) : Array(Int32)?
        octets = address.split('.')
        return unless octets.size == 4 && octets.all?(&.matches?(/\A[0-9]{1,3}\z/))

        values = octets.map(&.to_i)
        values if values.all? { |octet| octet <= 255 }
      end

      private def self.calendar_date?(value : String) : Bool
        match = /\A([0-9]{4})-([0-9]{2})-([0-9]{2})\z/.match(value)
        return false unless match

        year = OptionalRfc3339Timestamp.calendar_year(match[1].to_i)
        month, day = match[2].to_i, match[3].to_i
        1 <= month <= 12 && 1 <= day <= Time.days_in_month(year, month)
      end

      private def self.iso8601?(value : String) : Bool
        date, separator, time = value.partition('T')
        return false if separator.empty? || !iso8601_date?(date)

        match = /\A((?:[01][0-9]|2[0-4])(?:(?::[0-5][0-9]){1,2}|(?:[0-5][0-9]){1,2})?(?:[.,][0-9]+)?)(?:[Zz]|[+-](?:[01][0-9]|2[0-3])(?::?[0-5][0-9])?)?\z/.match(time)
        return false unless match
        clock = match[1]
        !clock.starts_with?("24") || clock.byte_slice(2).matches?(/\A[0:.,]*\z/)
      end

      private def self.iso8601_date?(date : String) : Bool
        if match = /\A([0-9]{4})(-?)([0-9]{2})\2([0-9]{2})\z/.match(date)
          return calendar_date?("#{match[1]}-#{match[3]}-#{match[4]}")
        end
        if match = /\A([0-9]{4})-?([0-9]{3})\z/.match(date)
          days = Time.days_in_year(OptionalRfc3339Timestamp.calendar_year(match[1].to_i))
          return 1 <= match[2].to_i <= days
        end
        if match = /\A([0-9]{4})(-?)W([0-9]{2})\2[1-7]\z/.match(date)
          # December 28 always belongs to the final ISO week of its year.
          year = OptionalRfc3339Timestamp.calendar_year(match[1].to_i)
          _, last_week = Time.utc(year, 12, 28).calendar_week
          return 1 <= match[3].to_i <= last_week
        end
        false
      end
    end
  end
end
