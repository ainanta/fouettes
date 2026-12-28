import cbor_gleam as cbor
import verb/schema

pub fn validate_when_closed_map_matches_accepts_test() {
  let schema_bytes =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("name"), cbor.Text("text")),
        #(cbor.Text("replicas"), cbor.Text("uint")),
      ]),
    )
  let argument =
    cbor.Map([
      #(cbor.Text("name"), cbor.Text("web")),
      #(cbor.Text("replicas"), cbor.Uint(2)),
    ])
  assert schema.validate(schema_bytes:, argument:) == Ok(Nil)
}

pub fn validate_when_map_field_is_missing_extra_or_wrong_rejects_test() {
  let schema_bytes =
    cbor.encode(cbor.Map([#(cbor.Text("name"), cbor.Text("text"))]))
  let missing = cbor.Map([])
  let extra =
    cbor.Map([
      #(cbor.Text("extra"), cbor.Uint(1)),
      #(cbor.Text("name"), cbor.Text("web")),
    ])
  let wrong = cbor.Map([#(cbor.Text("name"), cbor.Uint(1))])

  assert schema.validate(schema_bytes:, argument: missing)
    == Error(schema.ArgumentMismatch(path: "$", expected: "closed map"))
  assert schema.validate(schema_bytes:, argument: extra)
    == Error(schema.ArgumentMismatch(path: "$", expected: "closed map"))
  assert schema.validate(schema_bytes:, argument: wrong)
    == Error(schema.ArgumentMismatch(path: "$.name", expected: "text"))
}

pub fn validate_when_array_choice_and_literal_match_accepts_test() {
  let array_schema =
    cbor.encode(cbor.Map([#(cbor.Text("array"), cbor.Text("int"))]))
  assert schema.validate(
      schema_bytes: array_schema,
      argument: cbor.Array([cbor.Uint(1), cbor.Nint(1)]),
    )
    == Ok(Nil)

  let choice_schema =
    cbor.encode(
      cbor.Map([
        #(
          cbor.Text("choice"),
          cbor.Array([cbor.Text("uint"), cbor.Text("text")]),
        ),
      ]),
    )
  assert schema.validate(schema_bytes: choice_schema, argument: cbor.Text("ok"))
    == Ok(Nil)

  let literal_schema =
    cbor.encode(cbor.Map([#(cbor.Text("op"), cbor.Text("stop"))]))
  assert schema.validate(
      schema_bytes: literal_schema,
      argument: cbor.Map([#(cbor.Text("op"), cbor.Text("stop"))]),
    )
    == Ok(Nil)
}

pub fn validate_when_schema_is_malformed_or_unknown_rejects_test() {
  assert schema.validate(schema_bytes: <<0x18, 0>>, argument: cbor.Null)
    == Error(schema.SchemaMalformed(error: cbor.NonShortestForm))

  let empty_choice =
    cbor.encode(cbor.Map([#(cbor.Text("choice"), cbor.Array([]))]))
  assert schema.validate(schema_bytes: empty_choice, argument: cbor.Null)
    == Error(schema.InvalidSchema("choice must contain at least one option"))

  let non_text_field =
    cbor.encode(cbor.Map([#(cbor.Uint(1), cbor.Text("any"))]))
  assert schema.validate(
      schema_bytes: non_text_field,
      argument: cbor.Map([#(cbor.Uint(1), cbor.Null)]),
    )
    == Error(schema.InvalidSchema("record field names must be text"))
}

pub fn validate_when_choice_hides_invalid_branch_rejects_before_any_matches_test() {
  let empty_choice = cbor.Map([#(cbor.Text("choice"), cbor.Array([]))])
  let schema_bytes =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("choice"), cbor.Array([empty_choice, cbor.Text("any")])),
      ]),
    )
  assert schema.validate(schema_bytes:, argument: cbor.Null)
    == Error(schema.InvalidSchema("choice must contain at least one option"))
}
