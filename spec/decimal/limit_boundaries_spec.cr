require "./support"

# Boundary specs for Decimal128's own limits: 38 digits and scale 38 in a
# product, the scale argument of divide, round and rescale, the exponent
# saturation in parse, and the Int64 range of to_i64.

# The smallest positive value at *scale*: 0.00…01.
private def unit_at(scale : UInt8) : Mica::Decimal128
  dec("0.#{"0" * (scale - 1)}1")
end

# 2**64 + 5: an exponent that a 64-bit accumulator without saturation would
# wrap to 5.
private WRAPS_TO_5 = "18446744073709551621"

private def overflow_message(text : String) : String
  "#{text.inspect} needs more than 38 digits or a scale above 38"
end

describe Mica::Decimal128 do
  describe "#*" do
    max = dec(NINES_38)

    context "at the boundary: 38 digits and scale 38" do
      it "keeps -max and max times 1 and reaches 38 nines from 38 threes times 3" do
        product = -max * dec("1")
        product.to_s.should eq "-#{NINES_38}"
        product.scale.should eq 0
        (max * dec("1")).to_s.should eq NINES_38
        (dec("3" * 38) * dec("3")).to_s.should eq NINES_38
      end

      it "multiplies two values of scale 19 to coefficient 1 at scale 38" do
        product = unit_at(19) * unit_at(19)
        product.coefficient.should eq 1
        product.scale.should eq 38
      end
    end

    context "just past the boundary: 39 digits or scale 39" do
      it "raises OverflowError for -max times 1.0 and times -1.0, max times 1.0, and 38 threes and a 4 times 3" do
        [{-max, dec("1.0")}, {-max, dec("-1.0")}, {max, dec("1.0")}, {dec("#{"3" * 37}4"), dec("3")}].each do |(left, right)|
          error = expect_raises(Mica::Decimal128::OverflowError) { left * right }
          error.message.should eq "the product needs more than 38 digits"
        end
      end

      it "raises OverflowError for a product of scale 39" do
        error = expect_raises(Mica::Decimal128::OverflowError) { unit_at(20) * unit_at(19) }
        error.message.should eq "the product's scale 39 is above 38"
      end
    end
  end

  describe "scale argument of #divide, #round and #rescale" do
    one = dec("1")
    three = dec("3")

    context "at the boundary: scale 0" do
      it "rounds, divides and rescales to scale 0" do
        rounded = dec("1.5").round(0, :ties_even)
        rounded.to_s.should eq "2"
        quotient = one.divide(three, 0, :truncate)
        quotient.to_s.should eq "0"
        quotient.scale.should eq 0
        dec("1.0").rescale(0).to_s.should eq "1"
      end
    end

    context "at the boundary: scale 38" do
      it "divides, rescales and rounds at scale 38" do
        one.divide(three, 38, :truncate).to_s.should eq "0.#{"3" * 38}"
        dec("0.5").rescale(38).to_s.should eq "0.5#{"0" * 37}"
        dec("0.5").round(38, :floor).to_s.should eq "0.5"
      end
    end

    {-1, 39}.each do |scale|
      context "just past the boundary: scale #{scale}" do
        it "raises ArgumentError from each of the three" do
          message = "Decimal128 scale must be within 0..38, not #{scale}"
          expect_raises(ArgumentError) { one.divide(three, scale, :truncate) }.message.should eq message
          expect_raises(ArgumentError) { dec("0.5").round(scale, :floor) }.message.should eq message
          expect_raises(ArgumentError) { dec("0.5").rescale(scale) }.message.should eq message
        end
      end
    end
  end

  describe ".parse exponent" do
    context "at the boundary: zero with a large negative exponent, at and past the saturation point" do
      it "reads zero at scale 38" do
        {"0e-999999", "0e-1000000", "0e-1000001", "0e-99999999999999999999", "0e-#{WRAPS_TO_5}"}.each do |text|
          value = dec(text)
          value.zero?.should be_true
          value.scale.should eq 38
        end
      end
    end

    context "at the boundary: zero with a large positive exponent, at and past the saturation point" do
      it "reads zero at scale 0" do
        {"0e999999", "0e1000000", "0e1000001", "0e99999999999999999999", "0e#{WRAPS_TO_5}"}.each do |text|
          value = dec(text)
          value.zero?.should be_true
          value.scale.should eq 0
        end
      end
    end

    context "just past the boundary: a nonzero value with a large negative exponent" do
      it "raises OverflowError on each side of the saturation point" do
        {"1e-999999", "1e-1000000", "1e-1000001", "1e-99999999999999999999", "1e-#{WRAPS_TO_5}"}.each do |text|
          expect_raises(Mica::Decimal128::OverflowError) { dec(text) }.message.should eq overflow_message(text)
        end
      end
    end

    context "just past the boundary: a nonzero value with a large positive exponent" do
      it "raises OverflowError on each side of the saturation point" do
        {"1e999999", "1e1000000", "1e1000001", "1e99999999999999999999", "1e#{WRAPS_TO_5}"}.each do |text|
          expect_raises(Mica::Decimal128::OverflowError) { dec(text) }.message.should eq overflow_message(text)
        end
      end
    end
  end

  describe "#to_i64" do
    context "at the boundary: Int64::MIN and Int64::MAX" do
      it "converts them, truncating a fraction toward zero" do
        dec("-9223372036854775808").to_i64.should eq Int64::MIN
        dec("-9223372036854775808.9").to_i64.should eq Int64::MIN
        dec("9223372036854775807").to_i64.should eq Int64::MAX
        dec("9223372036854775807.9").to_i64.should eq Int64::MAX
      end
    end

    context "just past the boundary: one past Int64::MIN and Int64::MAX" do
      it "raises OverflowError naming the value" do
        error = expect_raises(Mica::Decimal128::OverflowError) { dec("-9223372036854775809").to_i64 }
        error.message.should eq "-9223372036854775809 does not fit Int64"
        error = expect_raises(Mica::Decimal128::OverflowError) { dec("9223372036854775808").to_i64 }
        error.message.should eq "9223372036854775808 does not fit Int64"
        error = expect_raises(Mica::Decimal128::OverflowError) { dec("9223372036854775808.0").to_i64 }
        error.message.should eq "9223372036854775808.0 does not fit Int64"
      end
    end
  end
end
