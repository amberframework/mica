module Mica::QUIC
  # What this end has learned about ECN on the path (RFC 9000, section
  # 13.4.2).
  enum EcnValidationOutcome
    # This end sends every packet as not-ECT, so ECN is not in use and
    # there is no marking to validate; the peer's counts are recorded only.
    NotMarking
    # The peer reported a nonzero ECT(0) or ECT(1) count, a codepoint this
    # end never applied (section 13.4.2.1): validation fails, and ECN stays
    # off on this path (section 13.4.2.2).
    Failed
  end
end
