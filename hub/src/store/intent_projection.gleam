//// Live Intent status and event projections over durable journal and response rows.
//// 基于持久 journal 与响应行的实时 Intent 状态和事件投影。

import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import intent
import sqlight
import store/connection.{type Store}

/// Summary: current status of one accepted Intent.
/// 一个已受理 Intent 的当前状态。
/// Invariants: result retains the original response bytes; rejected received_at
/// remains absent because admission rejections are not terminal response rows.
/// 不变量：result 保留原始响应字节；拒收不形成终态响应行，因此其 received_at 缺省。
pub type Status {
  Status(
    intent_id: BitArray,
    goal_id: String,
    state: String,
    result: Option(BitArray),
    reason: Option(String),
    received_at: Option(Int),
  )
}

/// Summary: one immutable projected event with deterministic wire bytes.
/// 一条具有确定性线上字节的不可变投影事件。
pub type Event {
  Event(sequence: Int, occurred_at: String, encoded: BitArray)
}

/// Summary: durable-row decoding or storage failures.
/// 持久行解码或存储失败。
pub type ProjectionError {
  SqlError(error: sqlight.Error)
  IntentError(error: intent.IntentError)
  InvalidData
}

type RawJournal {
  RawJournal(
    encoded_intent: BitArray,
    accepted_at: Int,
    path: String,
    occurred_at: String,
  )
}

type Journal {
  Journal(work_order: intent.Intent, path: String, occurred_at: String)
}

type Terminal {
  Terminal(
    state: String,
    result: Option(BitArray),
    reason: Option(String),
    received_at: Int,
    occurred_at: String,
  )
}

type Rejected {
  Rejected(occurred_at: String, reason: String, detail: BitArray)
}

type EventSeed {
  EventSeed(
    action: String,
    status: String,
    occurred_at: String,
    detail: BitArray,
  )
}

/// Summary: lists every journaled Intent identifier in stable byte order.
/// 以稳定字节顺序列出全部已落 journal 的 Intent 标识。
pub fn list_ids(store: Store) -> Result(List(BitArray), ProjectionError) {
  sqlight.query(
    "SELECT intent_id FROM twrite_journal ORDER BY intent_id",
    on: connection.connection(store),
    with: [],
    expecting: decode.at([0], decode.bit_array),
  )
  |> result.map_error(SqlError)
}

/// Summary: resolves one Intent status directly from authoritative rows.
/// 直接从权威记录解析一个 Intent 状态。
/// Invariants: terminal responses take precedence over an earlier admission rejection.
/// 不变量：终态响应优先于较早的准入拒收。
pub fn get_status(
  store: Store,
  intent_id: BitArray,
) -> Result(Option(Status), ProjectionError) {
  use journal <- result.try(get_journal(store, intent_id))
  case journal {
    None -> Ok(None)
    Some(journal) -> {
      use terminal <- result.try(get_terminal(store, intent_id))
      use rejected <- result.try(get_rejected(store, journal))
      let status = case terminal {
        Some(terminal) ->
          Status(
            intent_id:,
            goal_id: journal.work_order.goal_id,
            state: terminal.state,
            result: terminal.result,
            reason: terminal.reason,
            received_at: Some(terminal.received_at),
          )
        None ->
          case rejected {
            Some(rejected) ->
              Status(
                intent_id:,
                goal_id: journal.work_order.goal_id,
                state: "rejected",
                result: None,
                reason: Some(rejected.reason),
                received_at: None,
              )
            None ->
              Status(
                intent_id:,
                goal_id: journal.work_order.goal_id,
                state: "accepted",
                result: None,
                reason: None,
                received_at: None,
              )
          }
      }
      Ok(Some(status))
    }
  }
}

/// Summary: rebuilds a stable event prefix without storing a second event log.
/// 重建稳定事件前缀，不保存第二份事件日志。
/// Invariants: acceptance is first, an optional rejection follows, and an immutable
/// terminal response is last. 不变量：受理在前，可选拒收随后，不可变终态最后。
pub fn list_events(
  store: Store,
  intent_id: BitArray,
) -> Result(List(Event), ProjectionError) {
  use journal <- result.try(get_journal(store, intent_id))
  case journal {
    None -> Ok([])
    Some(journal) -> {
      use terminal <- result.try(get_terminal(store, intent_id))
      use rejected <- result.try(get_rejected(store, journal))
      let accepted =
        EventSeed(
          action: "intent.accepted",
          status: "accepted",
          occurred_at: journal.occurred_at,
          detail: cbor.encode(
            cbor.Map([
              #(cbor.Text("path"), cbor.Text(journal.path)),
            ]),
          ),
        )
      let rejected_events = case rejected {
        Some(rejected) -> [
          EventSeed(
            action: "intent.rejected",
            status: "rejected",
            occurred_at: rejected.occurred_at,
            detail: rejected.detail,
          ),
        ]
        None -> []
      }
      let terminal_events = case terminal {
        Some(terminal) -> [
          EventSeed(
            action: "intent." <> terminal.state,
            status: terminal.state,
            occurred_at: terminal.occurred_at,
            detail: cbor.encode(
              cbor.Map([
                #(cbor.Text("reason"), case terminal.reason {
                  Some(reason) -> cbor.Text(reason)
                  None -> cbor.Null
                }),
              ]),
            ),
          ),
        ]
        None -> []
      }
      Ok(encode_events(
        [accepted, ..list.append(rejected_events, terminal_events)],
        journal.work_order,
        1,
      ))
    }
  }
}

/// Summary: encodes one status as a closed deterministic CBOR map.
/// 将一个状态编码为封闭确定性 CBOR map。
pub fn encode_status(status: Status) -> BitArray {
  cbor.encode(
    cbor.Map([
      #(cbor.Text("goal_id"), cbor.Text(status.goal_id)),
      #(cbor.Text("intent_id"), cbor.Bytes(status.intent_id)),
      #(cbor.Text("received_at"), case status.received_at {
        Some(value) -> cbor.Uint(value)
        None -> cbor.Null
      }),
      #(cbor.Text("reason"), case status.reason {
        Some(value) -> cbor.Text(value)
        None -> cbor.Null
      }),
      #(cbor.Text("result"), case status.result {
        Some(value) -> cbor.Bytes(value)
        None -> cbor.Null
      }),
      #(cbor.Text("state"), cbor.Text(status.state)),
    ]),
  )
}

fn get_journal(
  store: Store,
  intent_id: BitArray,
) -> Result(Option(Journal), ProjectionError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT intent, accepted_at, path, strftime('%Y-%m-%dT%H:%M:%fZ', accepted_at / 1000.0, 'unixepoch') FROM twrite_journal WHERE intent_id = ?",
      on: connection.connection(store),
      with: [sqlight.blob(intent_id)],
      expecting: raw_journal_decoder(),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [] -> Ok(None)
    [raw] -> {
      use work_order <- result.try(
        intent.decode(raw.encoded_intent) |> result.map_error(IntentError),
      )
      Ok(
        Some(Journal(work_order:, path: raw.path, occurred_at: raw.occurred_at)),
      )
    }
    _ -> Error(InvalidData)
  }
}

fn get_terminal(
  store: Store,
  intent_id: BitArray,
) -> Result(Option(Terminal), ProjectionError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT status, result, uncertain_reason, received_at, strftime('%Y-%m-%dT%H:%M:%fZ', received_at / 1000.0, 'unixepoch') FROM intent_responses WHERE intent_id = ?",
      on: connection.connection(store),
      with: [sqlight.blob(intent_id)],
      expecting: terminal_decoder(),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [] -> Ok(None)
    [terminal] -> Ok(Some(terminal))
    _ -> Error(InvalidData)
  }
}

fn get_rejected(
  store: Store,
  journal: Journal,
) -> Result(Option(Rejected), ProjectionError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT occurred_at, detail FROM audit WHERE action = 'intent.rejected' AND path = ? ORDER BY id",
      on: connection.connection(store),
      with: [sqlight.text(journal.path)],
      expecting: rejected_decoder(),
    )
    |> result.map_error(SqlError),
  )
  use decoded <- result.try(
    list.try_map(rows, fn(row) {
      let #(occurred_at, detail) = row
      use #(intent_id, reason) <- result.try(decode_rejection(detail))
      Ok(#(intent_id, Rejected(occurred_at:, reason:, detail:)))
    }),
  )
  decoded
  |> list.filter(fn(candidate) { candidate.0 == journal.work_order.intent_id })
  |> fn(candidates) {
    case candidates {
      [#(_, rejected), ..] -> Ok(Some(rejected))
      [] -> Ok(None)
    }
  }
}

fn decode_rejection(
  detail: BitArray,
) -> Result(#(BitArray, String), ProjectionError) {
  use decoded <- result.try(
    cbor.decode(detail) |> result.replace_error(InvalidData),
  )
  case decoded {
    cbor.Map(fields) ->
      case
        list.key_find(fields, cbor.Text("intent_id")),
        list.key_find(fields, cbor.Text("reason"))
      {
        Ok(cbor.Bytes(intent_id)), Ok(cbor.Text(reason)) ->
          Ok(#(intent_id, reason))
        _, _ -> Error(InvalidData)
      }
    _ -> Error(InvalidData)
  }
}

fn encode_events(
  seeds: List(EventSeed),
  work_order: intent.Intent,
  sequence: Int,
) -> List(Event) {
  case seeds {
    [] -> []
    [seed, ..rest] -> {
      let encoded =
        cbor.encode(
          cbor.Map([
            #(cbor.Text("action"), cbor.Text(seed.action)),
            #(cbor.Text("detail"), cbor.Bytes(seed.detail)),
            #(cbor.Text("goal_id"), cbor.Text(work_order.goal_id)),
            #(cbor.Text("intent_id"), cbor.Bytes(work_order.intent_id)),
            #(cbor.Text("occurred_at"), cbor.Text(seed.occurred_at)),
            #(cbor.Text("sequence"), cbor.Uint(sequence)),
            #(cbor.Text("status"), cbor.Text(seed.status)),
          ]),
        )
      [
        Event(sequence:, occurred_at: seed.occurred_at, encoded:),
        ..encode_events(rest, work_order, sequence + 1)
      ]
    }
  }
}

fn raw_journal_decoder() -> decode.Decoder(RawJournal) {
  use encoded_intent <- decode.subfield([0], decode.bit_array)
  use accepted_at <- decode.subfield([1], decode.int)
  use path <- decode.subfield([2], decode.string)
  use occurred_at <- decode.subfield([3], decode.string)
  decode.success(RawJournal(encoded_intent:, accepted_at:, path:, occurred_at:))
}

fn terminal_decoder() -> decode.Decoder(Terminal) {
  use state <- decode.subfield([0], decode.string)
  use result_bytes <- decode.subfield([1], decode.optional(decode.bit_array))
  use reason <- decode.subfield([2], decode.optional(decode.string))
  use received_at <- decode.subfield([3], decode.int)
  use occurred_at <- decode.subfield([4], decode.string)
  decode.success(Terminal(
    state:,
    result: result_bytes,
    reason:,
    received_at:,
    occurred_at:,
  ))
}

fn rejected_decoder() -> decode.Decoder(#(String, BitArray)) {
  use occurred_at <- decode.subfield([0], decode.string)
  use detail <- decode.subfield([1], decode.bit_array)
  decode.success(#(occurred_at, detail))
}
