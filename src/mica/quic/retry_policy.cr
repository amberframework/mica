module Mica::QUIC
  # Decides whether a `ServerEndpoint` asks a new client to prove its
  # address with a Retry before it creates a connection (RFC 9000, section
  # 8.1.2). A client whose Initial carries a valid token is never asked.
  #
  # ```
  # Mica::QUIC::RetryPolicy.always
  # Mica::QUIC::RetryPolicy.never
  # Mica::QUIC::RetryPolicy.decided_by { |peer_address, now| handshakes_per_second(now) > 500 }
  # ```
  struct RetryPolicy
    # Which rule the policy follows.
    enum Rule
      Always
      Never
      DecidedByPredicate
    end

    getter rule : Rule
    @predicate : Proc(PeerAddress, Time::Span, Bool)?

    private def initialize(@rule : Rule, @predicate : Proc(PeerAddress, Time::Span, Bool)? = nil)
    end

    # Returns a policy that sends a Retry to every client without a valid
    # token.
    def self.always : self
      new(Rule::Always)
    end

    # Returns a policy that never sends a Retry.
    def self.never : self
      new(Rule::Never)
    end

    # Returns a policy that sends a Retry when the block returns true for
    # the client's address and the endpoint's monotonic clock (Amber drives
    # it by the handshake rate).
    def self.decided_by(&predicate : PeerAddress, Time::Span -> Bool) : self
      new(Rule::DecidedByPredicate, predicate)
    end

    # Returns true when a client at *peer_address* without a valid token
    # must be sent a Retry at *now*.
    def requires_address_validation?(peer_address : PeerAddress, now : Time::Span) : Bool
      predicate = @predicate
      case @rule
      in .always? then true
      in .never?  then false
      in .decided_by_predicate?
        predicate ? predicate.call(peer_address, now) : false
      end
    end
  end
end
