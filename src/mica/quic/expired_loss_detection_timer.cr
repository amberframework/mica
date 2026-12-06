module Mica::QUIC
  # What the loss detection timer did when it expired (RFC 9002, Appendix
  # A.9): declared packets of `level` lost by the time threshold, or, when
  # `has_the_probe_timeout_expired?`, asked for one or two probe packets
  # in `level`.
  struct ExpiredLossDetectionTimer
    getter level : EncryptionLevel
    # The packets declared lost by the time threshold; empty on a PTO.
    getter list_of_lost_packets : Array(SentPacket)
    # True when the timer was the probe timeout (PTO), false when it was
    # the time threshold loss timer.
    getter? has_the_probe_timeout_expired : Bool

    def initialize(@level : EncryptionLevel, @list_of_lost_packets : Array(SentPacket), *,
                   @has_the_probe_timeout_expired : Bool)
    end
  end
end
