import bridge
import bridge/json
import bridge/schema as bridge_schema
import cbor_gleam as cbor
import gleam/bit_array
import gleam/list
import gleam/string

pub fn encode_when_integer_spellings_and_key_order_differ_normalizes_bytes_test() {
  let schema =
    record_schema([#("count", cbor.Text("uint")), #("name", cbor.Text("text"))])
  let assert Ok(first) =
    bridge.encode(<<"{\"name\":\"web\",\"count\":1}">>, schema)
  let assert Ok(second) =
    bridge.encode(<<" { \"count\" : 1.0, \"name\" : \"web\" } ">>, schema)

  assert first == second
  assert bit_array.base16_encode(first) == "A2646E616D656377656265636F756E7401"
}

pub fn encode_when_object_has_duplicate_decoded_keys_rejects_test() {
  let schema = cbor.encode(cbor.Text("any"))
  assert bridge.encode(<<"{\"a\":1,\"a\":2}">>, schema)
    == Error(bridge.InvalidJson(json.DuplicateKey))
  assert bridge.encode(<<"{\"outer\":{\"a\":1,\"\\u0061\":2}}">>, schema)
    == Error(bridge.InvalidJson(json.DuplicateKey))
}

pub fn encode_when_record_has_undefined_or_missing_fields_rejects_test() {
  let schema = record_schema([#("count", cbor.Text("uint"))])
  assert bridge.encode(<<"{\"count\":1,\"extra\":true}">>, schema)
    == Error(
      bridge.InvalidArguments(bridge_schema.ArgumentMismatch(
        path: "$.extra",
        expected: "defined field",
      )),
    )
  assert bridge.encode(<<"{}">>, schema)
    == Error(
      bridge.InvalidArguments(bridge_schema.ArgumentMismatch(
        path: "$.count",
        expected: "required field",
      )),
    )
}

pub fn encode_when_shuffled_nested_records_differ_produces_identical_bytes_test() {
  let schema =
    record_schema([
      #(
        "outer",
        cbor.Map([
          #(cbor.Text("a"), cbor.Text("uint")),
          #(cbor.Text("b"), cbor.Text("text")),
        ]),
      ),
      #("z", cbor.Text("bool")),
    ])
  let assert Ok(first) =
    bridge.encode(<<"{\"z\":true,\"outer\":{\"b\":\"x\",\"a\":2}}">>, schema)
  let assert Ok(second) =
    bridge.encode(<<"{\"outer\":{\"a\":2.0,\"b\":\"x\"},\"z\":true}">>, schema)
  assert first == second
  assert bit_array.base16_encode(first)
    == "A2617A F5 656F75746572 A2 6161 02 6162 6178"
    |> string.replace(" ", "")
}

pub fn encode_when_all_m0_schema_forms_match_types_values_test() {
  let schema =
    record_schema([
      #("array", cbor.Map([#(cbor.Text("array"), cbor.Text("int"))])),
      #("bool", cbor.Text("bool")),
      #("bytes", cbor.Text("bytes")),
      #(
        "choice",
        cbor.Map([
          #(
            cbor.Text("choice"),
            cbor.Array([cbor.Text("text"), cbor.Text("uint")]),
          ),
        ]),
      ),
      #("const", cbor.Map([#(cbor.Text("const"), cbor.Uint(1))])),
      #("float", cbor.Text("float")),
      #("int", cbor.Text("int")),
      #("null", cbor.Text("null")),
      #("number", cbor.Text("number")),
      #("text", cbor.Text("text")),
      #("tuple", cbor.Array([cbor.Text("uint"), cbor.Text("text")])),
      #("uint", cbor.Text("uint")),
    ])
  let body =
    bit_array.from_string(
      "{\"array\":[1,-2.0],\"bool\":true,\"bytes\":{\"$bytes\":\"00aF\"},\"choice\":3,\"const\":1.0,\"float\":1,\"int\":-2,\"null\":null,\"number\":1.5,\"text\":\"ok\",\"tuple\":[4,\"x\"],\"uint\":1e3}",
    )
  let assert Ok(encoded) = bridge.encode(body, schema)
  let assert Ok(cbor.Map(entries)) = cbor.decode(encoded)

  assert list.key_find(entries, cbor.Text("array"))
    == Ok(cbor.Array([cbor.Uint(1), cbor.Nint(1)]))
  assert list.key_find(entries, cbor.Text("bytes"))
    == Ok(cbor.Bytes(<<0, 175>>))
  assert list.key_find(entries, cbor.Text("choice")) == Ok(cbor.Uint(3))
  assert list.key_find(entries, cbor.Text("const")) == Ok(cbor.Uint(1))
  assert list.key_find(entries, cbor.Text("float")) == Ok(cbor.Float(1.0))
  assert list.key_find(entries, cbor.Text("int")) == Ok(cbor.Nint(1))
  assert list.key_find(entries, cbor.Text("number")) == Ok(cbor.Float(1.5))
  assert list.key_find(entries, cbor.Text("tuple"))
    == Ok(cbor.Array([cbor.Uint(4), cbor.Text("x")]))
  assert list.key_find(entries, cbor.Text("uint")) == Ok(cbor.Uint(1000))
}

pub fn encode_when_integer_is_fractional_or_out_of_range_rejects_test() {
  let uint_schema = cbor.encode(cbor.Text("uint"))
  let int_schema = cbor.encode(cbor.Text("int"))
  assert is_mismatch(bridge.encode(<<"1.5">>, uint_schema), "uint")
  assert is_mismatch(
    bridge.encode(<<"18446744073709551616">>, uint_schema),
    "uint",
  )
  assert is_mismatch(
    bridge.encode(<<"-18446744073709551617">>, int_schema),
    "int",
  )

  let assert Ok(maximum) =
    bridge.encode(<<"18446744073709551615.000">>, uint_schema)
  assert cbor.decode(maximum) == Ok(cbor.Uint(0xFFFF_FFFF_FFFF_FFFF))
  let assert Ok(minimum) =
    bridge.encode(<<"-18446744073709551616">>, int_schema)
  assert cbor.decode(minimum) == Ok(cbor.Nint(0xFFFF_FFFF_FFFF_FFFF))
  let assert Ok(negative_zero) = bridge.encode(<<"-0.0">>, int_schema)
  assert cbor.decode(negative_zero) == Ok(cbor.Uint(0))
}

pub fn encode_when_choice_order_changes_numeric_type_uses_first_match_test() {
  let float_first =
    cbor.encode(
      cbor.Map([
        #(
          cbor.Text("choice"),
          cbor.Array([cbor.Text("float"), cbor.Text("uint")]),
        ),
      ]),
    )
  let uint_first =
    cbor.encode(
      cbor.Map([
        #(
          cbor.Text("choice"),
          cbor.Array([cbor.Text("uint"), cbor.Text("float")]),
        ),
      ]),
    )
  let assert Ok(float_encoded) = bridge.encode(<<"1">>, float_first)
  let assert Ok(uint_encoded) = bridge.encode(<<"1">>, uint_first)
  assert cbor.decode(float_encoded) == Ok(cbor.Float(1.0))
  assert cbor.decode(uint_encoded) == Ok(cbor.Uint(1))
}

pub fn encode_when_choice_has_no_match_or_no_options_rejects_test() {
  let choices =
    cbor.encode(
      cbor.Map([
        #(
          cbor.Text("choice"),
          cbor.Array([cbor.Text("text"), cbor.Text("uint")]),
        ),
      ]),
    )
  assert is_mismatch(bridge.encode(<<"true">>, choices), "choice")
  let empty = cbor.encode(cbor.Map([#(cbor.Text("choice"), cbor.Array([]))]))
  assert bridge.encode(<<"null">>, empty)
    == Error(
      bridge.InvalidArguments(bridge_schema.InvalidSchema(
        "choice must contain at least one option",
      )),
    )
}

pub fn encode_when_invalid_choice_branch_would_otherwise_match_any_rejects_schema_test() {
  let empty_choice = cbor.Map([#(cbor.Text("choice"), cbor.Array([]))])
  let hidden =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("choice"), cbor.Array([empty_choice, cbor.Text("any")])),
      ]),
    )
  let nested =
    cbor.encode(
      cbor.Map([
        #(
          cbor.Text("choice"),
          cbor.Array([
            cbor.Map([#(cbor.Text("array"), empty_choice)]),
            cbor.Text("any"),
          ]),
        ),
      ]),
    )
  list.each([hidden, nested], fn(schema) {
    assert bridge.encode(<<"null">>, schema)
      == Error(
        bridge.InvalidArguments(bridge_schema.InvalidSchema(
          "choice must contain at least one option",
        )),
      )
  })
}

pub fn parse_when_number_or_string_grammar_is_invalid_rejects_test() {
  let invalid = [
    <<"01">>,
    <<"1.">>,
    <<"1e">>,
    <<"[1,]">>,
    <<"{\"a\":1,}">>,
    <<"\"\\uD800\"">>,
    <<"\"\\uDC00\"">>,
    <<"{\"a\":1} trailing">>,
  ]
  list.each(invalid, fn(body) {
    assert json.parse(body) == Error(json.InvalidSyntax)
  })
  assert json.parse(<<0xFF>>) == Error(json.InvalidUtf8)
}

pub fn parse_when_unicode_escape_is_valid_decodes_before_duplicate_check_test() {
  let assert Ok(json.Object([#("😀", json.Number("1"))])) =
    json.parse(<<"{\"\\uD83D\\uDE00\":1}">>)
}

fn record_schema(fields: List(#(String, cbor.Value))) -> BitArray {
  cbor.encode(
    cbor.Map(list.map(fields, fn(field) { #(cbor.Text(field.0), field.1) })),
  )
}

fn is_mismatch(
  result: Result(BitArray, bridge.BridgeError),
  expected: String,
) -> Bool {
  case result {
    Error(bridge.InvalidArguments(bridge_schema.ArgumentMismatch(
      path: "$",
      expected: actual,
    ))) -> actual == expected
    _ -> False
  }
}
