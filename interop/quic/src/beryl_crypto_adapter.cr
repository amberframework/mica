# This harness lives inside Mica and tests this very tree, so it requires
# the tree's own source directly; only Beryl comes through shards.
require "../../../src/mica/quic"
require "beryl"

# Adapts Beryl's QUIC-TLS (RFC 9001) to Mica's abstract crypto boundary.
# Amber gets the same three classes in card H3-4; this copy serves the
# interop server only.
module QuicInterop
  def self.beryl_level_for(level : Mica::QUIC::EncryptionLevel) : Beryl::QUIC::EncryptionLevel
    if level.initial?
      Beryl::QUIC::EncryptionLevel::Initial
    elsif level.handshake?
      Beryl::QUIC::EncryptionLevel::Handshake
    else
      Beryl::QUIC::EncryptionLevel::Application
    end
  end

  def self.mica_level_for(level : Beryl::QUIC::EncryptionLevel) : Mica::QUIC::EncryptionLevel
    if level.initial?
      Mica::QUIC::EncryptionLevel::Initial
    elsif level.handshake?
      Mica::QUIC::EncryptionLevel::Handshake
    else
      Mica::QUIC::EncryptionLevel::Application
    end
  end

  def self.installed_keys_for(beryl_keys : Beryl::QUIC::InstalledKeys) : Mica::QUIC::InstalledKeys
    Mica::QUIC::InstalledKeys.new(mica_level_for(beryl_keys.level),
      BerylPacketProtector.new(beryl_keys.read_protection),
      BerylPacketProtector.new(beryl_keys.write_protection))
  end

  class BerylPacketProtector < Mica::QUIC::PacketProtector
    def initialize(@protection : Beryl::QUIC::PacketProtection)
    end

    def tag_bytesize : Int32
      @protection.tag_bytesize
    end

    def seal(packet_number : UInt64, header : Bytes, plaintext : Bytes) : Bytes
      @protection.seal(packet_number, header, plaintext)
    end

    def open(packet_number : UInt64, header : Bytes, ciphertext_and_tag : Bytes) : Bytes?
      @protection.open(packet_number, header, ciphertext_and_tag)
    end

    def header_protection_mask(sample : Bytes) : Bytes
      @protection.header_protection_mask(sample)
    end

    def header_protection_mask(sample : Bytes, into mask : Bytes) : Nil
      @protection.header_protection_mask(sample, into: mask)
    end
  end

  class BerylInitialKeysProvider < Mica::QUIC::InitialKeysProvider
    def initial_keys_for(client_destination_connection_id : Bytes) : Mica::QUIC::InstalledKeys
      read_protection, write_protection = Beryl::QUIC::PacketProtection.initial_pair_for_server(client_destination_connection_id)
      Mica::QUIC::InstalledKeys.new(Mica::QUIC::EncryptionLevel::Initial,
        BerylPacketProtector.new(read_protection), BerylPacketProtector.new(write_protection))
    end
  end

  class BerylHandshakeDriver < Mica::QUIC::HandshakeDriver
    def initialize(context : Beryl::TLS::Context::Server, local_transport_parameters : Bytes)
      @handshake = Beryl::QUIC::ServerHandshake.new(context, local_transport_parameters)
    end

    def receive_crypto_data(level : Mica::QUIC::EncryptionLevel, data : Bytes) : Nil
      @handshake.receive_crypto_data(QuicInterop.beryl_level_for(level), data)
    rescue error : Beryl::QUIC::HandshakeError
      # Beryl names the QUIC code: CRYPTO_ERROR plus the alert, or
      # PROTOCOL_VIOLATION where RFC 9001 sections 4.1.3 and 8.4 assign it.
      raise Mica::QUIC::HandshakeFailure.new(error.alert_description.value.to_u8, error.message || "the TLS handshake failed",
        transport_error_code: error.transport_error_code)
    end

    def take_crypto_data_to_send(level : Mica::QUIC::EncryptionLevel) : Bytes
      @handshake.take_crypto_data_to_send(QuicInterop.beryl_level_for(level))
    end

    def take_list_of_installed_keys : Array(Mica::QUIC::InstalledKeys)
      @handshake.take_list_of_installed_keys.map { |beryl_keys| QuicInterop.installed_keys_for(beryl_keys) }
    end

    def complete? : Bool
      @handshake.complete?
    end

    def peer_transport_parameters : Bytes?
      @handshake.peer_transport_parameters
    end

    def alpn_protocol : String?
      @handshake.alpn_protocol
    end

    def wipe : Nil
      @handshake.wipe
    end
  end
end
