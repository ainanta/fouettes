//// Whitelisted precondition parser and evaluator; no general-purpose eval.
//// 白名单前置条件解析与求值；不提供通用 eval。

import gleam/list
import gleam/result
import gleam/string

/// Summary: read-only facts used by whitelisted predicates.
/// 白名单谓词使用的只读事实集合。
pub type Context {
  Context(
    services: List(String),
    states: List(#(String, String)),
    online_nodes: List(String),
  )
}

/// Summary: closed M0 expression grammar.
/// 封闭的 M0 表达式语法树。
pub type Expression {
  Literal(value: Bool)
  Not(expression: Expression)
  And(left: Expression, right: Expression)
  Or(left: Expression, right: Expression)
  ServiceExists(name: String)
  StateEquals(target: String, expected: String)
  NodeOnline(name: String)
}

/// Summary: expression rejection with a human-readable parse reason.
/// 带可读解析原因的表达式拒绝。
pub type ParseError {
  ParseError(reason: String)
}

type Token {
  Name(String)
  Text(String)
  LeftParen
  RightParen
  Comma
  NotToken
  AndToken
  OrToken
  End
}

/// Summary: parses exactly one closed precondition expression.
/// 解析恰好一个完整的前置条件表达式。
/// Errors: unknown predicates, malformed strings, trailing tokens, and every
/// construct outside the whitelist return ParseError.
/// 未知谓词、畸形字符串、尾随 token 及白名单外语法均返回 ParseError。
pub fn parse(input: String) -> Result(Expression, ParseError) {
  use tokens <- result.try(lex(string.to_graphemes(input), []))
  use #(expression, rest) <- result.try(parse_or(tokens))
  case rest {
    [End] -> Ok(expression)
    _ -> Error(ParseError("trailing tokens"))
  }
}

/// Summary: evaluates an already parsed expression against supplied facts.
/// 使用调用方提供的事实对已解析表达式求值。
/// Invariants: performs lookups only; no IO, mutation, or dynamic code execution.
/// 不变量：仅查表，无 IO、变更或动态代码执行。
pub fn evaluate(expression: Expression, context: Context) -> Bool {
  case expression {
    Literal(value:) -> value
    Not(expression:) -> !evaluate(expression, context)
    And(left:, right:) -> evaluate(left, context) && evaluate(right, context)
    Or(left:, right:) -> evaluate(left, context) || evaluate(right, context)
    ServiceExists(name:) -> list.contains(context.services, name)
    StateEquals(target:, expected:) ->
      list.contains(context.states, #(target, expected))
    NodeOnline(name:) -> list.contains(context.online_nodes, name)
  }
}

fn lex(
  chars: List(String),
  acc: List(Token),
) -> Result(List(Token), ParseError) {
  case chars {
    [] -> Ok(list.reverse([End, ..acc]))
    [" ", ..rest] | ["\t", ..rest] | ["\n", ..rest] | ["\r", ..rest] ->
      lex(rest, acc)
    ["(", ..rest] -> lex(rest, [LeftParen, ..acc])
    [")", ..rest] -> lex(rest, [RightParen, ..acc])
    [",", ..rest] -> lex(rest, [Comma, ..acc])
    ["!", ..rest] -> lex(rest, [NotToken, ..acc])
    ["&", "&", ..rest] -> lex(rest, [AndToken, ..acc])
    ["|", "|", ..rest] -> lex(rest, [OrToken, ..acc])
    ["\"", ..rest] -> {
      use #(value, remaining) <- result.try(parse_string(rest, []))
      lex(remaining, [Text(value), ..acc])
    }
    _ -> {
      let #(name, rest) = take_name(chars, [])
      case name {
        "" -> Error(ParseError("unexpected character"))
        _ -> lex(rest, [Name(name), ..acc])
      }
    }
  }
}

fn parse_string(
  chars: List(String),
  acc: List(String),
) -> Result(#(String, List(String)), ParseError) {
  case chars {
    [] -> Error(ParseError("unterminated string"))
    ["\"", ..rest] -> Ok(#(string.concat(list.reverse(acc)), rest))
    ["\\", escaped, ..rest] ->
      case escaped {
        "\"" | "\\" | "/" -> parse_string(rest, [escaped, ..acc])
        "n" -> parse_string(rest, ["\n", ..acc])
        "r" -> parse_string(rest, ["\r", ..acc])
        "t" -> parse_string(rest, ["\t", ..acc])
        _ -> Error(ParseError("unsupported string escape"))
      }
    [char, ..rest] -> parse_string(rest, [char, ..acc])
  }
}

fn take_name(
  chars: List(String),
  acc: List(String),
) -> #(String, List(String)) {
  case chars {
    [char, ..rest]
      if char != " "
      && char != "\t"
      && char != "\n"
      && char != "\r"
      && char != "("
      && char != ")"
      && char != ","
      && char != "!"
      && char != "&"
      && char != "|"
      && char != "\""
    -> take_name(rest, [char, ..acc])
    _ -> #(string.concat(list.reverse(acc)), chars)
  }
}

fn parse_or(
  tokens: List(Token),
) -> Result(#(Expression, List(Token)), ParseError) {
  use #(left, rest) <- result.try(parse_and(tokens))
  case rest {
    [OrToken, ..remaining] -> {
      use #(right, final) <- result.try(parse_or(remaining))
      Ok(#(Or(left:, right:), final))
    }
    _ -> Ok(#(left, rest))
  }
}

fn parse_and(
  tokens: List(Token),
) -> Result(#(Expression, List(Token)), ParseError) {
  use #(left, rest) <- result.try(parse_unary(tokens))
  case rest {
    [AndToken, ..remaining] -> {
      use #(right, final) <- result.try(parse_and(remaining))
      Ok(#(And(left:, right:), final))
    }
    _ -> Ok(#(left, rest))
  }
}

fn parse_unary(
  tokens: List(Token),
) -> Result(#(Expression, List(Token)), ParseError) {
  case tokens {
    [NotToken, ..rest] -> {
      use #(expression, final) <- result.try(parse_unary(rest))
      Ok(#(Not(expression:), final))
    }
    _ -> parse_primary(tokens)
  }
}

fn parse_primary(
  tokens: List(Token),
) -> Result(#(Expression, List(Token)), ParseError) {
  case tokens {
    [Name("true"), ..rest] -> Ok(#(Literal(True), rest))
    [Name("false"), ..rest] -> Ok(#(Literal(False), rest))
    [LeftParen, ..rest] -> {
      use #(expression, remaining) <- result.try(parse_or(rest))
      case remaining {
        [RightParen, ..final] -> Ok(#(expression, final))
        _ -> Error(ParseError("expected closing parenthesis"))
      }
    }
    [Name(name), LeftParen, ..rest] -> parse_predicate(name, rest)
    _ -> Error(ParseError("expected predicate, boolean, or parenthesis"))
  }
}

fn parse_predicate(
  name: String,
  tokens: List(Token),
) -> Result(#(Expression, List(Token)), ParseError) {
  case name {
    "service_exists" -> {
      use #(service, rest) <- result.try(expect_text(tokens))
      use final <- result.try(expect_right_paren(rest))
      Ok(#(ServiceExists(service), final))
    }
    "node_online" -> {
      use #(node, rest) <- result.try(expect_text(tokens))
      use final <- result.try(expect_right_paren(rest))
      Ok(#(NodeOnline(node), final))
    }
    "state_equals" -> {
      use #(target, rest) <- result.try(expect_text(tokens))
      use rest <- result.try(expect_comma(rest))
      use #(expected, rest) <- result.try(expect_text(rest))
      use final <- result.try(expect_right_paren(rest))
      Ok(#(StateEquals(target:, expected:), final))
    }
    _ -> Error(ParseError("unknown predicate"))
  }
}

fn expect_text(
  tokens: List(Token),
) -> Result(#(String, List(Token)), ParseError) {
  case tokens {
    [Text(value), ..rest] -> Ok(#(value, rest))
    _ -> Error(ParseError("expected quoted text"))
  }
}

fn expect_comma(tokens: List(Token)) -> Result(List(Token), ParseError) {
  case tokens {
    [Comma, ..rest] -> Ok(rest)
    _ -> Error(ParseError("expected comma"))
  }
}

fn expect_right_paren(tokens: List(Token)) -> Result(List(Token), ParseError) {
  case tokens {
    [RightParen, ..rest] -> Ok(rest)
    _ -> Error(ParseError("expected closing parenthesis"))
  }
}
