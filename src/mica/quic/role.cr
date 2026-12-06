module Mica::QUIC
  # Which end of a connection sent something, such as a set of transport
  # parameters (some parameters only a server may send).
  enum Role
    Client
    Server
  end
end
