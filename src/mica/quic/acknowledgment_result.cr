module Mica::QUIC
  # What processing one ACK frame changed: the packets it newly
  # acknowledged and the packets it let loss detection declare lost.
  record AcknowledgmentResult, list_of_newly_acknowledged_packets : Array(SentPacket),
    list_of_lost_packets : Array(SentPacket)
end
