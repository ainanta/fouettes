//! Length-prefixed frame codec with an optional tokio transport adapter.
//! 长度前缀帧编解码及可选 tokio 传输适配器。

use std::fmt;

#[cfg(feature = "executor-io")]
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

/// Summary: maximum CBOR body size, excluding the four-byte length prefix.
/// 最大 CBOR body 长度，不包含四字节长度前缀。
pub const MAX_FRAME_BODY_LEN: usize = 1024 * 1024;
const PREFIX_LEN: usize = 4;

/// Summary: one complete length-prefixed frame whose body does not exceed 1 MiB.
/// 一个完整的长度前缀帧，其 body 不超过 1 MiB。
///
/// Invariants: construction and decoding enforce `MAX_FRAME_BODY_LEN`; the body is opaque here.
/// 不变量：构造与解码均执行 `MAX_FRAME_BODY_LEN`；本层不解释 body。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frame {
    body: Vec<u8>,
}

impl Frame {
    /// Summary: constructs a frame from an opaque body.
    /// 从不透明 body 构造帧。
    ///
    /// Params: `body` may be empty but must not exceed `MAX_FRAME_BODY_LEN`.
    /// 参数 `body` 可为空，但不得超过 `MAX_FRAME_BODY_LEN`。
    /// Errors: returns `FrameTooLarge` without truncating or normalizing the body.
    /// 超过上限时返回 `FrameTooLarge`，不截断或规范化 body。
    pub fn new(body: Vec<u8>) -> Result<Self, FrameError> {
        validate_body_len(body.len())?;
        Ok(Self { body })
    }

    /// Summary: borrows the opaque frame body.
    /// 借用不透明帧 body。
    pub fn body(&self) -> &[u8] {
        &self.body
    }

    /// Summary: consumes the frame and returns its body without copying.
    /// 消费帧并返回 body，不发生复制。
    pub fn into_body(self) -> Vec<u8> {
        self.body
    }

    /// Summary: encodes the four-byte big-endian prefix followed by the body.
    /// 编码四字节大端前缀及其后的 body。
    ///
    /// Returns: exactly `4 + body.len()` bytes; the invariant guarantees the u32 prefix fits.
    /// 返回恰好 `4 + body.len()` 字节；不变量保证长度可由 u32 前缀表示。
    pub fn encode(&self) -> Vec<u8> {
        let mut encoded = Vec::with_capacity(PREFIX_LEN + self.body.len());
        encoded.extend_from_slice(&(self.body.len() as u32).to_be_bytes());
        encoded.extend_from_slice(&self.body);
        encoded
    }

    /// Summary: decodes exactly one complete frame from a byte slice.
    /// 从字节切片解码恰好一个完整帧。
    ///
    /// Params: `bytes` must contain one prefix and one body, with no trailing bytes.
    /// 参数 `bytes` 必须包含一个前缀和一个 body，不得有尾随字节。
    /// Errors: rejects short prefixes, oversized declarations, truncation, and trailing bytes.
    /// 拒绝短前缀、超长声明、截断及尾随字节。
    pub fn decode(bytes: &[u8]) -> Result<Self, FrameError> {
        if bytes.len() < PREFIX_LEN {
            return Err(FrameError::MissingPrefix {
                actual: bytes.len(),
            });
        }
        let declared = u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
        validate_body_len(declared)?;
        let actual = bytes.len() - PREFIX_LEN;
        if declared != actual {
            return Err(FrameError::LengthMismatch { declared, actual });
        }
        Self::new(bytes[PREFIX_LEN..].to_vec())
    }
}

/// Summary: reads one frame from a tokio asynchronous byte stream.
/// 从 tokio 异步字节流读取一个帧。
///
/// Params: the stream may split or coalesce writes arbitrarily; each call consumes exactly one frame.
/// 输入流可任意拆分或合并写入；每次调用恰好消费一个帧。
/// Returns: a bounded frame after both prefix and body have been read completely.
/// 前缀与 body 完整读入后返回长度受限的帧。
/// Errors: I/O errors include EOF; oversized bodies are rejected after the prefix, before allocation.
/// I/O 错误包含 EOF；超长 body 在读取前缀后、分配内存前拒绝。
/// Concurrency: callers must not run concurrent reads on the same stream.
/// 并发：调用方不得在同一流上并发读取。
/// Side effects: awaits stream reads and allocates at most `MAX_FRAME_BODY_LEN` body bytes.
/// 副作用：等待流读取，最多分配 `MAX_FRAME_BODY_LEN` 字节 body。
#[cfg(feature = "executor-io")]
pub async fn read_frame<R>(reader: &mut R) -> Result<Frame, FrameError>
where
    R: AsyncRead + Unpin,
{
    let mut prefix = [0_u8; PREFIX_LEN];
    reader
        .read_exact(&mut prefix)
        .await
        .map_err(FrameError::Io)?;
    let body_len = u32::from_be_bytes(prefix) as usize;
    validate_body_len(body_len)?;
    let mut body = vec![0_u8; body_len];
    reader.read_exact(&mut body).await.map_err(FrameError::Io)?;
    Frame::new(body)
}

/// Summary: writes and flushes one complete frame to a tokio asynchronous byte stream.
/// 向 tokio 异步字节流写入并刷新一个完整帧。
///
/// Errors: returns the first I/O error; a failed write can leave a partial frame on the stream.
/// 返回首个 I/O 错误；写入失败可能在流上留下半个帧。
/// Concurrency: callers must serialize writes to preserve frame boundaries.
/// 并发：调用方必须串行写入以保持帧边界。
/// Side effects: awaits prefix/body writes and a flush; does not retry or apply a timeout.
/// 副作用：等待前缀、body 写入及刷新；不重试，也不内置超时。
#[cfg(feature = "executor-io")]
pub async fn write_frame<W>(writer: &mut W, frame: &Frame) -> Result<(), FrameError>
where
    W: AsyncWrite + Unpin,
{
    let prefix = (frame.body.len() as u32).to_be_bytes();
    writer.write_all(&prefix).await.map_err(FrameError::Io)?;
    writer
        .write_all(&frame.body)
        .await
        .map_err(FrameError::Io)?;
    writer.flush().await.map_err(FrameError::Io)
}

fn validate_body_len(length: usize) -> Result<(), FrameError> {
    if length > MAX_FRAME_BODY_LEN {
        return Err(FrameError::FrameTooLarge { length });
    }
    Ok(())
}

/// Summary: frame construction, delimitation, and transport rejection categories.
/// 帧构造、边界及传输拒绝类别。
#[derive(Debug)]
pub enum FrameError {
    /// Fewer than four bytes were supplied for a synchronous frame prefix.
    /// 同步帧前缀不足四字节。
    MissingPrefix {
        /// Number of bytes actually supplied. 实际提供的字节数。
        actual: usize,
    },
    /// Declared and actual body lengths differ, including truncation and trailing bytes.
    /// 声明与实际 body 长度不同，包括截断及尾随字节。
    LengthMismatch {
        /// Body length declared by the prefix. 前缀声明的 body 长度。
        declared: usize,
        /// Body length actually supplied. 实际提供的 body 长度。
        actual: usize,
    },
    /// Body length exceeds 1 MiB. body 长度超过 1 MiB。
    FrameTooLarge {
        /// Rejected body length in bytes. 被拒绝的 body 字节长度。
        length: usize,
    },
    /// Underlying asynchronous stream operation failed. 底层异步流操作失败。
    #[cfg(feature = "executor-io")]
    Io(std::io::Error),
}

impl fmt::Display for FrameError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingPrefix { actual } => {
                write!(formatter, "frame prefix requires four bytes, got {actual}")
            }
            Self::LengthMismatch { declared, actual } => write!(
                formatter,
                "frame body length mismatch: declared {declared}, got {actual}"
            ),
            Self::FrameTooLarge { length } => write!(
                formatter,
                "frame body length {length} exceeds {MAX_FRAME_BODY_LEN} bytes"
            ),
            #[cfg(feature = "executor-io")]
            Self::Io(error) => write!(formatter, "frame I/O failed: {error}"),
        }
    }
}

impl std::error::Error for FrameError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            #[cfg(feature = "executor-io")]
            Self::Io(error) => Some(error),
            _ => None,
        }
    }
}
