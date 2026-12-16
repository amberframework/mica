require "../spec_helper"

private def elapsed(&) : Time::Span
  started = Time.instant
  yield
  Time.instant - started
end

describe "Mica security defaults" do
  it_satisfies "MICA-ENTITY-AMPLIFICATION", "stops the billion laughs attack quickly" do
    lol = String.build do |io|
      io << %(<?xml version="1.0"?><!DOCTYPE lolz [<!ENTITY lol "lol">)
      (1..9).each { |level| io << %(<!ENTITY lol#{level} ") << "&lol#{level == 1 ? "" : level - 1};" * 10 << %(">) }
      io << %(]><lolz>&lol9;</lolz>)
    end
    time = elapsed do
      expect_raises(Mica::LimitExceededError, /max_entity_expansions/) { Mica::XML.parse(lol) }
    end
    time.should be < 1.second
  end

  it_satisfies "MICA-ENTITY-AMPLIFICATION", "stops the billion laughs attack inside attribute values" do
    lol = String.build do |io|
      io << %(<!DOCTYPE lolz [<!ENTITY lol "lol">)
      (1..9).each { |level| io << %(<!ENTITY lol#{level} ") << "&lol#{level == 1 ? "" : level - 1};" * 10 << %(">) }
      io << %(]><lolz a="&lol9;"/>)
    end
    expect_raises(Mica::LimitExceededError) { Mica::XML.parse(lol) }
  end

  it_satisfies "MICA-ENTITY-AMPLIFICATION", "stops the quadratic blowup attack quickly" do
    big = "x" * 100_000
    xml = %(<!DOCTYPE r [<!ENTITY a "#{big}">]><r>#{"&a;" * 50_000}</r>)
    time = elapsed do
      expect_raises(Mica::LimitExceededError, /max_entity_expansion_bytes/) { Mica::XML.parse(xml) }
    end
    time.should be < 1.second
  end

  it_satisfies "MICA-LIMITS", "bounds attributes added from DTD defaults by count and by bytes" do
    xml = %(<!DOCTYPE r [<!ATTLIST e d CDATA "#{"x" * 1000}">]><r>#{"<e/>" * 2000}</r>)
    by_bytes = Mica::XML::ParserOptions.new(max_default_attribute_bytes: 100_000)
    expect_raises(Mica::LimitExceededError, /max_default_attribute_bytes/) { Mica::XML.parse(xml, by_bytes) }
    by_count = Mica::XML::ParserOptions.new(max_default_attributes: 1_000)
    expect_raises(Mica::LimitExceededError, /max_default_attributes/) { Mica::XML.parse(xml, by_count) }
    Mica::XML.parse(xml).xpath_float("count(//e[@d])").should eq(2000)
  end

  it_satisfies "MICA-LIMITS", "limits element nesting depth without recursion" do
    deep = "<a>" * 2000 + "</a>" * 2000
    expect_raises(Mica::LimitExceededError, /max_element_depth/) { Mica::XML.parse(deep) }
    Mica::XML.parse(deep, Mica::XML::ParserOptions.new(max_element_depth: 2000)).root.should_not be_nil
  end

  it_satisfies "MICA-LIMITS", "limits entity nesting depth" do
    entities = (1..30).map { |level| %(<!ENTITY e#{level} "&e#{level + 1};">) }.join + %(<!ENTITY e31 "x">)
    expect_raises(Mica::LimitExceededError, /max_entity_depth/) { Mica::XML.parse(%(<!DOCTYPE r [#{entities}]><r>&e1;</r>)) }
  end

  it_satisfies "MICA-LIMITS", "limits attributes per element, name length, token size and input size" do
    many = "<a " + (1..20).map { |index| %(a#{index}="1") }.join(' ') + "/>"
    expect_raises(Mica::LimitExceededError) { Mica::XML.parse(many, Mica::XML::ParserOptions.new(max_attributes: 10)) }
    expect_raises(Mica::LimitExceededError) { Mica::XML.parse("<#{"n" * 200}/>", Mica::XML::ParserOptions.new(max_name_bytes: 100)) }
    expect_raises(Mica::LimitExceededError) { Mica::XML.parse("<a>#{"t" * 5000}</a>", Mica::XML::ParserOptions.new(max_token_bytes: 1000)) }
    expect_raises(Mica::LimitExceededError) do
      Mica::XML.parse(IO::Memory.new("<a>#{"t" * 300_000}</a>"), Mica::XML::ParserOptions.new(max_token_bytes: 1000))
    end
    expect_raises(Mica::LimitExceededError) do
      Mica::XML.parse(IO::Memory.new("<a>#{"<b/>" * 100_000}</a>"), Mica::XML::ParserOptions.new(max_input_bytes: 10_000_i64))
    end
  end

  it_satisfies "MICA-NO-EXTERNAL", "never reads external DTDs or entities" do
    secret = File.tempname("mica-secret", ".txt")
    File.write(secret, "TOP-SECRET")
    begin
      xml = %(<!DOCTYPE r SYSTEM "file://#{secret}" [<!ENTITY s SYSTEM "file://#{secret}"><!ENTITY % p SYSTEM "file://#{secret}">%p;]><r>&s;</r>)
      document = Mica::XML.parse(xml)
      document.to_xml.should_not contain("TOP-SECRET")
      root_of(document).content.should eq("")
    ensure
      File.delete(secret)
    end
  end

  it_satisfies "MICA-HASH-FLOODING", "seeds name hashing per table" do
    Mica::XML::NameTable.new.intern("x").should eq(Mica::XML::NameTable.new.intern("x"))
  end
end

describe "Mica linear-time guards" do
  it "checks duplicate attributes on very wide elements in linear time" do
    wide = "<a " + (1..9_999).map { |index| %(a#{index}="1") }.join(' ') + "/>"
    started = Time.instant
    root_of(Mica::XML.parse(wide)).attributes.size.should eq(9_999)
    (Time.instant - started).should be < 1.second
    expect_raises(Mica::ParseError, /appears twice/) { Mica::XML.parse(wide.sub("/>", %( a5000="2"/>))) }
  end

  it "merges text split by many entity boundaries in linear time" do
    xml = %(<!DOCTYPE r [<!ENTITY e "]">]><r>#{"#{"t" * 1000}&e;" * 5_000}</r>)
    started = Time.instant
    root_of(Mica::XML.parse(xml)).content.size.should eq(5_000 * 1001)
    (Time.instant - started).should be < 1.second
  end
end

private def element_with_attributes(count : Int32) : String
  "<a " + (1..count).map { |index| %(a#{index}="1") }.join(' ') + "/>"
end

private def limit_error(xml : String, options : Mica::XML::ParserOptions, message : String) : Mica::LimitExceededError
  error = expect_raises(Mica::LimitExceededError, message) { Mica::XML.parse(xml, options) }
  error.class.should eq(Mica::LimitExceededError)
  error
end

private def content_model(depth : Int32) : String
  "<!DOCTYPE r [<!ELEMENT r " + "(" * depth + "a" + ")" * depth + ">]><r/>"
end

describe "max_attributes boundaries (XML 1.0 3.1)" do
  context "at the boundary: 0 attributes under 0, and 10 under 10, written or defaulted" do
    it_satisfies "MICA-LIMITS", "accepts an element with exactly max_attributes attributes" do
      Mica::XML.parse("<a/>", Mica::XML::ParserOptions.new(max_attributes: 0)).xpath_float("count(/a/@*)").should eq(0)
      ten = Mica::XML::ParserOptions.new(max_attributes: 10)
      Mica::XML.parse(element_with_attributes(10), ten).xpath_float("count(/a/@*)").should eq(10)
      nine_and_a_default = %(<!DOCTYPE a [<!ATTLIST a d CDATA "x">]>) + element_with_attributes(9)
      Mica::XML.parse(nine_and_a_default, ten).xpath_float("count(/a/@*)").should eq(10)
    end
  end

  context "just past the boundary: -1, one attribute under 0, and 11 under 10" do
    it_satisfies "MICA-LIMITS", "refuses a negative limit and the attribute, written or defaulted, past the limit" do
      expect_raises(ArgumentError, "max_attributes must not be negative") do
        Mica::XML::ParserOptions.new(max_attributes: -1)
      end
      limit_error(%(<a b="1"/>), Mica::XML::ParserOptions.new(max_attributes: 0),
        "Element has more than max_attributes (0) attributes").byte_offset.should eq(3)
      ten = Mica::XML::ParserOptions.new(max_attributes: 10)
      eleven = element_with_attributes(11)
      limit_error(eleven, ten, "Element has more than max_attributes (10) attributes")
        .byte_offset.should eq(eleven.index!("a11"))
      ten_and_a_default = %(<!DOCTYPE a [<!ATTLIST a d CDATA "x">]>) + element_with_attributes(10)
      limit_error(ten_and_a_default, ten, "Element has more than max_attributes (10) attributes")
    end
  end
end

describe "max_default_attributes boundaries (XML 1.0 3.3.2)" do
  context "at the boundary: 0 defaults under 0, and 10 under 10" do
    it_satisfies({"MICA-LIMITS", "XML10-3.3.2-defaults"}, "accepts exactly max_default_attributes defaults in one document") do
      unused = %(<!DOCTYPE r [<!ATTLIST e d CDATA "x">]><r/>)
      Mica::XML.parse(unused, Mica::XML::ParserOptions.new(max_default_attributes: 0)).root.should_not be_nil
      ten = %(<!DOCTYPE r [<!ATTLIST e d CDATA "x">]><r>#{"<e/>" * 10}</r>)
      Mica::XML.parse(ten, Mica::XML::ParserOptions.new(max_default_attributes: 10)).xpath_float("count(//e[@d])").should eq(10)
    end
  end

  context "just past the boundary: -1, one default under 0, and 11 under 10" do
    it_satisfies({"MICA-LIMITS", "XML10-3.3.2-defaults"}, "refuses a negative limit and the default past the limit") do
      expect_raises(ArgumentError, "max_default_attributes must not be negative") do
        Mica::XML::ParserOptions.new(max_default_attributes: -1)
      end
      limit_error(%(<!DOCTYPE r [<!ATTLIST r d CDATA "x">]><r/>), Mica::XML::ParserOptions.new(max_default_attributes: 0),
        "DTD default attributes exceed max_default_attributes (0)")
      eleven = %(<!DOCTYPE r [<!ATTLIST e d CDATA "x">]><r>#{"<e/>" * 11}</r>)
      error = limit_error(eleven, Mica::XML::ParserOptions.new(max_default_attributes: 10),
        "DTD default attributes exceed max_default_attributes (10)")
      # Raised at the eleventh <e/>.
      error.byte_offset.should be > eleven.index!("<e/>" * 10)
    end
  end
end

describe "max_default_attribute_bytes boundaries (XML 1.0 3.3.2)" do
  context "at the boundary: an empty default under 0, and 10 ten-byte defaults under 100" do
    it_satisfies({"MICA-LIMITS", "XML10-3.3.2-defaults"}, "accepts default values that total exactly max_default_attribute_bytes") do
      empty = %(<!DOCTYPE r [<!ATTLIST e d CDATA "">]><r><e/></r>)
      Mica::XML.parse(empty, Mica::XML::ParserOptions.new(max_default_attribute_bytes: 0_i64)).xpath_float("count(//e[@d])").should eq(1)
      hundred = %(<!DOCTYPE r [<!ATTLIST e d CDATA "#{"x" * 10}">]><r>#{"<e/>" * 10}</r>)
      document = Mica::XML.parse(hundred, Mica::XML::ParserOptions.new(max_default_attribute_bytes: 100_i64))
      document.xpath_float("count(//e[@d])").should eq(10)
    end
  end

  context "just past the boundary: -1, a 1-byte default under 0, and 100 bytes under 99" do
    it_satisfies({"MICA-LIMITS", "XML10-3.3.2-defaults"}, "refuses a negative limit and the default that passes the byte total") do
      expect_raises(ArgumentError, "max_default_attribute_bytes must not be negative") do
        Mica::XML::ParserOptions.new(max_default_attribute_bytes: -1_i64)
      end
      limit_error(%(<!DOCTYPE r [<!ATTLIST e d CDATA "x">]><r><e/></r>), Mica::XML::ParserOptions.new(max_default_attribute_bytes: 0_i64),
        "DTD default attributes exceed max_default_attribute_bytes (0)")
      hundred = %(<!DOCTYPE r [<!ATTLIST e d CDATA "#{"x" * 10}">]><r>#{"<e/>" * 10}</r>)
      error = limit_error(hundred, Mica::XML::ParserOptions.new(max_default_attribute_bytes: 99_i64),
        "DTD default attributes exceed max_default_attribute_bytes (99)")
      # Raised at the tenth <e/>.
      error.byte_offset.should be > hundred.index!("<e/>" * 9)
    end
  end
end

describe "content-model nesting boundaries (XML 1.0 3.2.1, MAX_CONTENT_MODEL_DEPTH)" do
  context "at the boundary: one group and 256 nested groups" do
    it_satisfies "MICA-LIMITS", "accepts content models nested 1 and 256 groups deep" do
      Mica::XML.parse(content_model(1)).root.should_not be_nil
      Mica::XML.parse(content_model(256)).root.should_not be_nil
    end
  end

  context "just past the boundary: an empty group and 257 nested groups" do
    it_satisfies "MICA-LIMITS", "rejects an empty group as a syntax error and the 257th group as a limit" do
      empty = expect_raises(Mica::ParseError, "Expected a name") { Mica::XML.parse("<!DOCTYPE r [<!ELEMENT r ()>]><r/>") }
      empty.class.should eq(Mica::ParseError)
      xml = content_model(257)
      error = limit_error(xml, Mica::XML::ParserOptions.default, "Content model nested deeper than 256")
      # At the byte after the 257th '('.
      error.byte_offset.should eq("<!DOCTYPE r [<!ELEMENT r ".bytesize + 257)
    end
  end
end
