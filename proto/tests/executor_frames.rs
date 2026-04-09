//! Executor frame boundaries using in-memory tokio streams.
//! 使用 tokio 内存流验证 executor 帧边界。

use std::io::ErrorKind;

use fouettes_proto::{
    read_frame, write_frame, ExecutorMessage, Frame, FrameError, RegisterMessage,
    EXECUTOR_PROTOCOL_VERSION, MAX_FRAME_BODY_LEN,
};
use tokio::io::AsyncWriteExt;

#[test]
fn frame_decode_when_lengths_do_not_match_rejects() {
    assert!(matches!(
        Frame::decode(&[0, 0, 0]),
        Err(FrameError::MissingPrefix { actual: 3 })
    ));
    assert!(matches!(
        Frame::decode(&[0, 0, 0, 2, 0xa0]),
        Err(FrameError::LengthMismatch {
            declared: 2,
            actual: 1
        })
    ));
    assert!(matches!(
        Frame::decode(&[0, 0, 0, 0, 0xa0]),
        Err(FrameError::LengthMismatch {
            declared: 0,
            actual: 1
        })
    ));
}

#[tokio::test]
async fn frame_read_when_two_frames_are_coalesced_returns_each_boundary() {
    let first = Frame::new(vec![0xa0]).expect("small frame");
    let second = Frame::new(vec![0x81, 0x01]).expect("small frame");
    let mut bytes = first.encode();
    bytes.extend(second.encode());
    let (mut writer, mut reader) = tokio::io::duplex(bytes.len());
    let writer_task = async move {
        writer
            .write_all(&bytes)
            .await
            .expect("write coalesced frames");
    };
    let reader_task = async {
        let first_read = read_frame(&mut reader).await.expect("first frame");
        let second_read = read_frame(&mut reader).await.expect("second frame");
        (first_read, second_read)
    };
    let ((), (first_read, second_read)) = tokio::join!(writer_task, reader_task);
    assert_eq!(first_read, first);
    assert_eq!(second_read, second);
}

#[tokio::test]
async fn frame_read_when_every_byte_is_fragmented_reassembles_one_frame() {
    let expected = Frame::new((0..=255).collect()).expect("small frame");
    let bytes = expected.encode();
    let (mut writer, mut reader) = tokio::io::duplex(7);
    let writer_task = async move {
        for byte in bytes {
            writer.write_all(&[byte]).await.expect("write fragment");
            tokio::task::yield_now().await;
        }
    };
    let reader_task = read_frame(&mut reader);
    let ((), actual) = tokio::join!(writer_task, reader_task);
    assert_eq!(actual.expect("reassembled frame"), expected);
}

#[tokio::test]
async fn frame_write_then_read_when_message_is_valid_preserves_body() {
    let message = ExecutorMessage::Register(RegisterMessage {
        protocol_version: EXECUTOR_PROTOCOL_VERSION,
        executor: "gleam-ref".to_owned(),
        executor_version: "0.1.0".to_owned(),
        verbs: vec!["demo.echo".to_owned()],
    });
    let frame = Frame::new(message.encode().expect("encode registration")).expect("bounded body");
    let (mut writer, mut reader) = tokio::io::duplex(16);
    let writer_task = async move { write_frame(&mut writer, &frame).await };
    let reader_task = read_frame(&mut reader);
    let (write_result, read_result) = tokio::join!(writer_task, reader_task);
    write_result.expect("write frame");
    let decoded = ExecutorMessage::decode(read_result.expect("read frame").body())
        .expect("decode registration");
    assert_eq!(decoded, message);
}

#[tokio::test]
async fn frame_read_when_declared_body_exceeds_limit_rejects_before_body() {
    let prefix = u32::try_from(MAX_FRAME_BODY_LEN + 1)
        .expect("test length fits u32")
        .to_be_bytes();
    let (mut writer, mut reader) = tokio::io::duplex(4);
    let writer_task = async move {
        writer
            .write_all(&prefix)
            .await
            .expect("write oversized prefix");
    };
    let reader_task = read_frame(&mut reader);
    let ((), result) = tokio::join!(writer_task, reader_task);
    assert!(matches!(
        result,
        Err(FrameError::FrameTooLarge { length }) if length == MAX_FRAME_BODY_LEN + 1
    ));
}

#[test]
fn frame_new_when_body_exceeds_limit_rejects() {
    assert!(matches!(
        Frame::new(vec![0; MAX_FRAME_BODY_LEN + 1]),
        Err(FrameError::FrameTooLarge { length }) if length == MAX_FRAME_BODY_LEN + 1
    ));
}

#[tokio::test]
async fn frame_read_when_body_ends_early_returns_unexpected_eof() {
    let (mut writer, mut reader) = tokio::io::duplex(8);
    let writer_task = async move {
        writer
            .write_all(&[0, 0, 0, 2, 0xa0])
            .await
            .expect("write truncated frame");
    };
    let reader_task = read_frame(&mut reader);
    let ((), result) = tokio::join!(writer_task, reader_task);
    assert!(matches!(
        result,
        Err(FrameError::Io(error)) if error.kind() == ErrorKind::UnexpectedEof
    ));
}
