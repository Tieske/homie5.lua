describe("homie5.datatypes", function()


  local datatypes


  before_each(function()
    datatypes = require "homie5.datatypes"
  end)



  describe("unpack.string", function()

    it("passes a plain string through unchanged", function()
      assert.equals("hello", datatypes.unpack.string({}, "hello"))
    end)


    it("decodes the empty-string placeholder back into an empty string", function()
      assert.equals("", datatypes.unpack.string({}, datatypes.EMPTY_STRING_PLACEHOLDER))
    end)

  end)



  describe("unpack.integer", function()

    it("parses a positive integer", function()
      assert.equals(42, (datatypes.unpack.integer({}, "42")))
    end)


    it("parses a negative integer", function()
      assert.equals(-7, (datatypes.unpack.integer({}, "-7")))
    end)


    it("rejects exponent notation", function()
      local v, err = datatypes.unpack.integer({}, "1e5")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a float", function()
      local v, err = datatypes.unpack.integer({}, "1.5")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects non-numeric input", function()
      local v, err = datatypes.unpack.integer({}, "abc")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("unpack.float", function()

    it("parses a plain float", function()
      assert.equals(3.5, (datatypes.unpack.float({}, "3.5")))
    end)


    it("parses an integer-looking value", function()
      assert.equals(3, (datatypes.unpack.float({}, "3")))
    end)


    it("parses a leading-dot fraction", function()
      assert.equals(0.5, (datatypes.unpack.float({}, ".5")))
    end)


    it("parses positive exponent notation", function()
      assert.equals(150, (datatypes.unpack.float({}, "1.5e2")))
    end)


    it("parses a signed exponent", function()
      assert.equals(0.015, (datatypes.unpack.float({}, "1.5e-2")))
    end)


    it("rejects hex float syntax", function()
      local v, err = datatypes.unpack.float({}, "0x1p0")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects non-numeric input", function()
      local v, err = datatypes.unpack.float({}, "abc")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("unpack.boolean", function()

    it("parses 'true'", function()
      assert.is_true(datatypes.unpack.boolean({}, "true"))
    end)


    it("parses 'false'", function()
      assert.is_false(datatypes.unpack.boolean({}, "false"))
    end)


    it("rejects anything else", function()
      local v, err = datatypes.unpack.boolean({}, "yes")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("unpack.color", function()

    it("parses an rgb value", function()
      assert.same({ r = 1, g = 2, b = 3 }, datatypes.unpack.color({}, "rgb,1,2,3"))
    end)


    it("parses an hsv value", function()
      assert.same({ h = 1, s = 2, v = 3 }, datatypes.unpack.color({}, "hsv,1,2,3"))
    end)


    it("parses an xyz value", function()
      assert.same({ x = 1, y = 2 }, datatypes.unpack.color({}, "xyz,1,2"))
    end)


    it("rejects a malformed value", function()
      local v, err = datatypes.unpack.color({}, "not-a-color")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("unpack.duration", function()

    it("parses hours, minutes and seconds", function()
      assert.equals(3 * 3600 + 4 * 60 + 5, (datatypes.unpack.duration({}, "PT3H4M5S")))
    end)


    it("parses seconds only", function()
      assert.equals(5, (datatypes.unpack.duration({}, "PT5S")))
    end)


    it("rejects a value without the 'PT' prefix", function()
      local v, err = datatypes.unpack.duration({}, "3H4M5S")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("unpack.json", function()

    it("decodes a json object", function()
      assert.same({ a = 1 }, datatypes.unpack.json({}, [[{"a":1}]]))
    end)


    it("rejects invalid json", function()
      local v, err = datatypes.unpack.json({}, "{not json")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("unpack.datetime", function()

    it("always reports as not implemented", function()
      local v, err = datatypes.unpack.datetime({}, "2026-01-01T00:00:00Z")
      assert.is_nil(v)
      assert.matches("not implemented", err)
    end)

  end)



  describe("validate.string", function()

    it("accepts a string", function()
      assert.equals("hi", (datatypes.validate.string({}, "hi")))
    end)


    it("rejects a non-string", function()
      local v, err = datatypes.validate.string({}, 5)
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate.integer", function()

    it("accepts a plain integer with no format", function()
      assert.equals(5, (datatypes.validate.integer({ format = nil }, 5)))
    end)


    it("rejects a non-integer number", function()
      local v, err = datatypes.validate.integer({}, 5.5)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a value outside min:max", function()
      local v, err = datatypes.validate.integer({ format = "0:10" }, 20)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rounds to the nearest step", function()
      assert.equals(10, (datatypes.validate.integer({ format = "0:100:5" }, 12)))
    end)

  end)



  describe("validate.float", function()

    it("accepts a plain float with no format", function()
      assert.equals(5.5, (datatypes.validate.float({}, 5.5)))
    end)


    it("rejects a value outside min:max", function()
      local v, err = datatypes.validate.float({ format = "0:10" }, 10.1)
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate.boolean", function()

    it("coerces any truthy value to true", function()
      assert.is_true(datatypes.validate.boolean({}, "anything"))
    end)


    it("coerces false to false", function()
      assert.is_false(datatypes.validate.boolean({}, false))
    end)

  end)



  describe("validate.enum", function()

    it("accepts a value present in the format list", function()
      assert.equals("b", (datatypes.validate.enum({ format = "a,b,c" }, "b")))
    end)


    it("rejects a value absent from the format list", function()
      local v, err = datatypes.validate.enum({ format = "a,b,c" }, "d")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a value containing a comma", function()
      local v, err = datatypes.validate.enum({ format = "a,b,c" }, "a,b")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate.color", function()

    it("accepts a complete rgb table", function()
      assert.same({ r = 1, g = 2, b = 3 }, datatypes.validate.color({ format = "rgb" }, {
        r = 1, g = 2, b = 3,
      }))
    end)


    it("calculates the missing xyz component", function()
      local v = datatypes.validate.color({ format = "xyz" }, { x = 0.3, y = 0.3 })
      assert.is_near(0.4, v.z, 0.0001)
    end)


    it("rejects an hsv hue outside 0..360", function()
      local v, err = datatypes.validate.color({ format = "hsv" }, { h = 361, s = 1, v = 1 })
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a non-table value", function()
      local v, err = datatypes.validate.color({ format = "rgb" }, "red")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate.duration", function()

    it("accepts a non-negative number", function()
      assert.equals(5, (datatypes.validate.duration({}, 5)))
    end)


    it("rejects a negative number", function()
      local v, err = datatypes.validate.duration({}, -1)
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)



  describe("validate.json", function()

    it("accepts any cjson-encodable value", function()
      assert.same({ a = 1 }, datatypes.validate.json({}, { a = 1 }))
    end)

  end)



  describe("pack.string / pack.integer / pack.float / pack.boolean", function()

    it("packs an empty string into the placeholder", function()
      assert.equals(datatypes.EMPTY_STRING_PLACEHOLDER, datatypes.pack.string({}, ""))
    end)


    it("packs a non-empty string unchanged", function()
      assert.equals("hi", datatypes.pack.string({}, "hi"))
    end)


    it("packs an integer as a string", function()
      assert.equals("42", datatypes.pack.integer({}, 42))
    end)


    it("packs a float as a string", function()
      assert.equals("3.5", datatypes.pack.float({}, 3.5))
    end)


    it("packs true/false as their string forms", function()
      assert.equals("true", datatypes.pack.boolean({}, true))
      assert.equals("false", datatypes.pack.boolean({}, false))
    end)

  end)



  describe("pack.color", function()

    it("packs an rgb value", function()
      assert.equals("rgb,1,2,3", datatypes.pack.color({ format = "rgb" }, { r = 1, g = 2, b = 3 }))
    end)

  end)



  describe("pack.duration", function()

    it("packs a round-trip value", function()
      assert.equals("PT1H1M1S", datatypes.pack.duration({}, 3661))
    end)


    it("packs zero as '0S'", function()
      assert.equals("PT0S", datatypes.pack.duration({}, 0))
    end)

  end)



  describe("pack.json", function()

    it("encodes a table", function()
      assert.equals('{"a":1}', datatypes.pack.json({}, { a = 1 }))
    end)

  end)



  describe("values_same()", function()

    it("compares plain values by equality", function()
      assert.is_true(datatypes.values_same("integer", 5, 5))
      assert.is_false(datatypes.values_same("integer", 5, 6))
    end)


    it("normalizes booleans before comparing", function()
      assert.is_true(datatypes.values_same("boolean", 1, true))
    end)


    it("deep-compares color tables", function()
      local a = { r = 1, g = 2, b = 3 }
      assert.is_true(datatypes.values_same("color", a, { r = 1, g = 2, b = 3 }))
      assert.is_false(datatypes.values_same("color", a, { r = 9, g = 2, b = 3 }))
    end)


    it("deep-compares json tables", function()
      assert.is_true(datatypes.values_same("json", { a = 1 }, { a = 1 }))
    end)

  end)



  describe("validate_format()", function()

    it("accepts a bare min:max:step for integer", function()
      assert.equals("0:10:2", (datatypes.validate_format("integer", "0:10:2")))
    end)


    it("rejects min greater than max", function()
      local v, err = datatypes.validate_format("integer", "10:0")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a non-positive step", function()
      local v, err = datatypes.validate_format("integer", "0:10:0")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("accepts a valid enum list", function()
      assert.equals("a,b,c", (datatypes.validate_format("enum", "a,b,c")))
    end)


    it("rejects an enum list with an empty entry", function()
      local v, err = datatypes.validate_format("enum", "a,,c")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an enum entry with surrounding whitespace", function()
      local v, err = datatypes.validate_format("enum", "a, b,c")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("accepts a valid boolean format", function()
      assert.equals("no,yes", (datatypes.validate_format("boolean", "no,yes")))
    end)


    it("accepts a valid color format", function()
      assert.equals("rgb,hsv", (datatypes.validate_format("color", "rgb,hsv")))
    end)


    it("rejects an unknown color format token", function()
      local v, err = datatypes.validate_format("color", "cmyk")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects an empty format string", function()
      local v, err = datatypes.validate_format("integer", "")
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects a non-string format", function()
      local v, err = datatypes.validate_format("integer", nil)
      assert.is_nil(v)
      assert.is_string(err)
    end)


    it("rejects any format for a datatype that doesn't use one", function()
      local v, err = datatypes.validate_format("string", "whatever")
      assert.is_nil(v)
      assert.is_string(err)
    end)

  end)

end)
