require "../spec_helper"
require "file_utils"
require "json"

private REPOSITORY_ROOT = File.expand_path(File.join(__DIR__, "..", ".."))
private VENDOR_SCRIPT   = File.join(REPOSITORY_ROOT, "scripts", "vendor_into.rb")

private def run_vendor_script(*arguments : String) : {Int32, String}
  output = IO::Memory.new
  status = Process.run("ruby", [VENDOR_SCRIPT] + arguments.to_a, output: output, error: output)
  {status.exit_code, output.to_s}
end

private def with_a_vendored_copy(&)
  destination = File.join(Dir.tempdir, "mica-vendor-into-#{Random::Secure.hex(8)}")
  begin
    exit_code, output = run_vendor_script("--commit", "HEAD", "--component", "deflate", "--namespace", "Carrier",
      "--destination", destination)
    fail "vendor_into.rb failed: #{output}" unless exit_code == 0
    yield destination
  ensure
    FileUtils.rm_rf(destination)
  end
end

describe "scripts/vendor_into.rb" do
  it "copies the deflate component under the carrier's namespace and pins every file" do
    with_a_vendored_copy do |destination|
      deflate_source = File.read(File.join(destination, "mica", "deflate.cr"))
      deflate_source.should contain("module Carrier::Mica::Deflate")
      File.read(File.join(destination, "mica", "gzip.cr")).should contain("module Carrier::Mica::Gzip")
      File.exists?(File.join(destination, "MICA_LICENSE")).should be_true
      File.exists?(File.join(destination, "mica", "regex.cr")).should be_false

      manifest = File.read(File.join(destination, "MICA_VENDORED.json"))
      manifest.should contain(%("namespace": "Carrier::Mica"))
      manifest.should contain(%("component": "deflate"))
      manifest.should contain(%("path": "mica/deflate/inflater.cr"))

      exit_code, output = run_vendor_script("--check", "--destination", destination)
      output.should contain("files match")
      exit_code.should eq(0)
    end
  end

  it "copies the compression component, Brotli's dictionary byte for byte" do
    destination = File.join(Dir.tempdir, "mica-vendor-into-#{Random::Secure.hex(8)}")
    begin
      exit_code, output = run_vendor_script("--commit", "HEAD", "--component", "compression", "--namespace", "Carrier",
        "--destination", destination)
      fail "vendor_into.rb failed: #{output}" unless exit_code == 0
      File.read(File.join(destination, "mica", "brotli.cr")).should contain("module Carrier::Mica::Brotli")
      File.read(File.join(destination, "mica", "brotli", "dictionary.bin")).to_slice
        .should eq(File.read(File.join(REPOSITORY_ROOT, "src", "mica", "brotli", "dictionary.bin")).to_slice)
      File.read(File.join(destination, "MICA_VENDORED.json")).should contain(%("component": "compression"))
      exit_code, output = run_vendor_script("--check", "--destination", destination)
      output.should contain("files match")
      exit_code.should eq(0)
    ensure
      FileUtils.rm_rf(destination)
    end
  end

  it "copies the http2 component: HTTP/2, HPACK and the core they use" do
    destination = File.join(Dir.tempdir, "mica-vendor-into-#{Random::Secure.hex(8)}")
    begin
      exit_code, output = run_vendor_script("--commit", "HEAD", "--component", "http2", "--namespace", "Carrier",
        "--destination", destination)
      fail "vendor_into.rb failed: #{output}" unless exit_code == 0
      File.read(File.join(destination, "mica", "http2", "connection.cr")).should contain("module Carrier::Mica::HTTP2")
      File.read(File.join(destination, "mica", "hpack.cr")).should contain("module Carrier::Mica::HPACK")
      File.exists?(File.join(destination, "mica", "core.cr")).should be_true
      File.exists?(File.join(destination, "mica", "deflate.cr")).should be_false
      File.read(File.join(destination, "MICA_VENDORED.json")).should contain(%("component": "http2"))
      exit_code, output = run_vendor_script("--check", "--destination", destination)
      output.should contain("files match")
      exit_code.should eq(0)
    ensure
      FileUtils.rm_rf(destination)
    end
  end

  it "vendors several components into one copy: compression and http2 together" do
    destination = File.join(Dir.tempdir, "mica-vendor-into-#{Random::Secure.hex(8)}")
    begin
      exit_code, output = run_vendor_script("--commit", "HEAD", "--component", "compression,http2", "--namespace", "Carrier",
        "--destination", destination)
      fail "vendor_into.rb failed: #{output}" unless exit_code == 0
      %w(deflate.cr gzip.cr brotli.cr hpack.cr http2.cr core.cr).each do |name|
        File.exists?(File.join(destination, "mica", name)).should be_true
      end
      File.read(File.join(destination, "mica", "brotli", "dictionary.bin")).to_slice
        .should eq(File.read(File.join(REPOSITORY_ROOT, "src", "mica", "brotli", "dictionary.bin")).to_slice)
      File.read(File.join(destination, "MICA_VENDORED.json")).should contain(%("component": "compression,http2"))
      # The renamed sources are laid out as the formatter wants them.
      format_output = IO::Memory.new
      format_status = Process.run(ENV["MICA_CRYSTAL"]? || "crystal", ["tool", "format", "--check", File.join(destination, "mica")],
        output: format_output, error: format_output)
      format_output.to_s.should eq("")
      format_status.success?.should be_true
      exit_code, output = run_vendor_script("--check", "--destination", destination)
      output.should contain("compression,http2")
      exit_code.should eq(0)
    ensure
      FileUtils.rm_rf(destination)
    end
  end

  it "refuses an unknown component inside a list" do
    exit_code, output = run_vendor_script("--commit", "HEAD", "--component", "http2,everything", "--namespace", "Carrier",
      "--destination", File.join(Dir.tempdir, "mica-vendor-into-unused"))
    output.should contain("everything is not a component")
    exit_code.should eq(1)
  end

  it "records the formatter and refuses a re-run whose formatter differs" do
    with_a_vendored_copy do |destination|
      manifest_path = File.join(destination, "MICA_VENDORED.json")
      formatter = JSON.parse(File.read(manifest_path))["formatter"]
      formatter["command"].as_s.should match(/\Acrystal(-alpha)?\z/)
      formatter["version"].as_s.should start_with("Crystal ")

      # The same formatter may re-vendor.
      arguments = {"--commit", "HEAD", "--component", "deflate", "--namespace", "Carrier", "--destination", destination}
      exit_code, output = run_vendor_script(*arguments)
      fail "vendor_into.rb failed: #{output}" unless exit_code == 0

      File.write(manifest_path, File.read(manifest_path).sub(formatter["version"].as_s, "Crystal 0.0.1 (2000-01-01)"))
      exit_code, output = run_vendor_script(*arguments)
      output.should contain("was formatted by #{formatter["command"].as_s} (Crystal 0.0.1 (2000-01-01))")
      exit_code.should eq(1)

      exit_code, output = run_vendor_script(*arguments, "--allow-formatter-change")
      fail "vendor_into.rb failed: #{output}" unless exit_code == 0
      JSON.parse(File.read(manifest_path))["formatter"].should eq(formatter)
    end
  end

  it "fails the check when a pinned file is edited" do
    with_a_vendored_copy do |destination|
      File.write(File.join(destination, "mica", "gzip.cr"), "# edited\n", mode: "a")
      exit_code, output = run_vendor_script("--check", "--destination", destination)
      output.should contain("does not match its pin")
      exit_code.should eq(1)
    end
  end

  it "fails the check when a file has no pin" do
    with_a_vendored_copy do |destination|
      File.write(File.join(destination, "mica", "added.cr"), "# added\n")
      exit_code, output = run_vendor_script("--check", "--destination", destination)
      output.should contain("files with no pin: mica/added.cr")
      exit_code.should eq(1)
    end
  end

  it "refuses a component it does not know" do
    exit_code, output = run_vendor_script("--commit", "HEAD", "--component", "everything", "--namespace", "Carrier",
      "--destination", File.join(Dir.tempdir, "mica-vendor-into-unused"))
    output.should contain("everything is not a component")
    exit_code.should eq(1)
  end
end
