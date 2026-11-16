//! Blocking 9P2000.L client with mandatory mutual TLS.
//! 强制双向 TLS 的阻塞式 9P2000.L 客户端。

use std::fmt;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::{Duration, Instant};

use fouettes_pki::{load_client_config, ClientTlsPaths};
use fouettes_proto::{validate_canonical_path, Qid, QidType};
use rustls::pki_types::ServerName;
use rustls::{ClientConnection, StreamOwned};

const PROTOCOL_VERSION: &str = "9P2000.L";
const MIN_MSIZE: u32 = 65_540;
const MAX_MSIZE: u32 = 131_072;
const READ_CHUNK_SIZE: usize = 65_536;
const MAX_READ_BYTES: usize = 16 * 1024 * 1024;
const MAX_DIRECTORY_ENTRIES: usize = 4_096;
const NO_FID: u32 = 0xFFFF_FFFF;
const NO_TAG: u16 = 0xFFFF;
const ROOT_FID: u32 = 0;
const T_VERSION: u8 = 100;
const R_VERSION: u8 = 101;
const T_ATTACH: u8 = 104;
const R_ATTACH: u8 = 105;
const T_WALK: u8 = 110;
const R_WALK: u8 = 111;
const T_READ: u8 = 116;
const R_READ: u8 = 117;
const T_WRITE: u8 = 118;
const R_WRITE: u8 = 119;
const T_CLUNK: u8 = 120;
const R_CLUNK: u8 = 121;
const T_GETATTR: u8 = 24;
const R_GETATTR: u8 = 25;
const R_ERROR: u8 = 7;
const GETATTR_ALL: u64 = 0x3FFF;

/// Summary: socket, identity and timeout inputs for one client connection.
/// 一个客户端连接的 socket、身份与超时输入。
#[derive(Clone, Debug)]
pub struct ConnectConfig {
    /// Host and port used for TCP resolution. 用于 TCP 解析的主机和端口。
    pub address: String,
    /// DNS name or IP address verified against the Hub certificate. 根据 Hub 证书验证的 DNS 名称或 IP 地址。
    pub server_name: String,
    /// CA and client certificate files. CA 与客户端证书文件。
    pub tls_paths: ClientTlsPaths,
    /// Timeout for DNS resolution, TCP connection and each socket operation. DNS 解析、TCP 连接与每次 socket 操作的统一超时。
    pub timeout: Duration,
}

/// Summary: one fully decoded QID with its synthetic attributes.
/// 一个完整解码的 QID 及其合成属性。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Stat {
    pub qid: Qid,
    pub mode: u32,
    pub size: u64,
}

/// Summary: one 9P directory entry and its continuation cookie.
/// 一个 9P 目录项及其续读 cookie。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct DirectoryEntry {
    pub name: String,
    pub qid: Qid,
    pub offset: u64,
    pub entry_type: u8,
}

/// Summary: transport, peer rejection or strict protocol decoding failure.
/// 传输、对端拒绝或严格协议解码失败。
#[derive(Debug)]
pub enum NinePError {
    Configuration(String),
    Transport(std::io::Error),
    Server(u32),
    PathNotFound,
    Protocol(String),
    ReadLimit { limit: usize },
    DirectoryLimit { limit: usize },
}

impl fmt::Display for NinePError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Configuration(message) => {
                write!(formatter, "client configuration failed: {message}")
            }
            Self::Transport(error) => write!(formatter, "9P transport failed: {error}"),
            Self::Server(errno) => write!(
                formatter,
                "Hub rejected the 9P operation with errno {errno}"
            ),
            Self::PathNotFound => formatter.write_str("Hub could not resolve the complete 9P path"),
            Self::Protocol(message) => write!(formatter, "invalid 9P response: {message}"),
            Self::ReadLimit { limit } => {
                write!(formatter, "9P file exceeds the {limit}-byte read limit")
            }
            Self::DirectoryLimit { limit } => {
                write!(
                    formatter,
                    "9P directory exceeds the {limit}-entry read limit"
                )
            }
        }
    }
}

impl std::error::Error for NinePError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Transport(error) => Some(error),
            _ => None,
        }
    }
}

impl From<std::io::Error> for NinePError {
    fn from(error: std::io::Error) -> Self {
        Self::Transport(error)
    }
}

type ClientStream = StreamOwned<ClientConnection, TcpStream>;

/// Summary: one negotiated, sequential 9P connection bound to a certificate identity.
/// 一个已协商、顺序执行且绑定证书身份的 9P 连接。
/// Concurrency: methods require exclusive access; one instance never issues concurrent requests.
/// 并发：方法要求独占访问；一个实例绝不并发发出请求。
pub struct NinePClient {
    stream: ClientStream,
    msize: u32,
    next_tag: u16,
    next_fid: u32,
}

impl NinePClient {
    /// Summary: connects with TLS 1.3 and client authentication, then negotiates and attaches `/`.
    /// 使用 TLS 1.3 与客户端认证连接，随后协商并 attach `/`。
    /// Errors: certificate, socket, negotiation and attach failures are returned without bypass options.
    /// 证书、socket、协商及 attach 失败均直接返回，不提供绕过选项。
    pub fn connect(config: &ConnectConfig) -> Result<Self, NinePError> {
        let tls = load_client_config(&config.tls_paths)
            .map_err(|error| NinePError::Configuration(error.to_string()))?;
        let server_name = ServerName::try_from(config.server_name.clone())
            .map_err(|_| NinePError::Configuration("invalid TLS server name".to_owned()))?;
        let tcp = connect_tcp(&config.address, config.timeout)?;
        tcp.set_read_timeout(Some(config.timeout))?;
        tcp.set_write_timeout(Some(config.timeout))?;
        let connection = ClientConnection::new(Arc::new(tls), server_name)
            .map_err(|error| NinePError::Configuration(error.to_string()))?;
        let stream = StreamOwned::new(connection, tcp);
        let mut client = Self {
            stream,
            msize: MAX_MSIZE,
            next_tag: 0,
            next_fid: ROOT_FID + 1,
        };
        client.negotiate()?;
        client.attach()?;
        Ok(client)
    }

    /// Summary: resolves one canonical path with Twalk and returns its live QID after Tclunk.
    /// 通过 Twalk 解析一个规范路径，并在 Tclunk 后返回其实时 QID。
    /// Errors: partial walks, malformed replies and clunk failures are rejected.
    /// 部分 walk、畸形响应及 clunk 失败均被拒绝。
    pub fn walk(&mut self, path: &str) -> Result<Qid, NinePError> {
        let (fid, qid) = self.open_path(path)?;
        self.clunk(fid)?;
        Ok(qid)
    }

    /// Summary: returns live synthetic attributes for a canonical path.
    /// 返回规范路径的实时合成属性。
    pub fn stat(&mut self, path: &str) -> Result<Stat, NinePError> {
        self.with_path_fid(path, |client, fid, _| {
            let mut body = Vec::new();
            push_u32(&mut body, fid);
            push_u64(&mut body, GETATTR_ALL);
            let response = client.request(T_GETATTR, body)?;
            parse_getattr(&response)
        })
    }

    /// Summary: reads a complete regular file with bounded pagination and no content cache.
    /// 通过有界分页读取完整普通文件，不缓存内容。
    /// Errors: files larger than 16 MiB and malformed or oversized replies are rejected.
    /// 超过 16 MiB 的文件以及畸形或超限响应均被拒绝。
    pub fn read(&mut self, path: &str) -> Result<Vec<u8>, NinePError> {
        self.with_path_fid(path, |client, fid, _| {
            read_bounded(MAX_READ_BYTES, |offset, count| {
                client.read_chunk(fid, offset, count)
            })
        })
    }

    /// Summary: lists a complete directory using server-issued continuation cookies.
    /// 使用服务端签发的续读 cookie 列出完整目录。
    pub fn list(&mut self, path: &str) -> Result<Vec<DirectoryEntry>, NinePError> {
        self.with_path_fid(path, |client, fid, _| {
            let mut entries = Vec::new();
            let mut offset = 0_u64;
            loop {
                let data = client.read_chunk(fid, offset, READ_CHUNK_SIZE)?;
                if data.is_empty() {
                    return Ok(entries);
                }
                let page = parse_directory(&data)?;
                let next = page.last().map(|entry| entry.offset).ok_or_else(|| {
                    NinePError::Protocol("non-empty directory page has no entries".to_owned())
                })?;
                if next <= offset {
                    return Err(NinePError::Protocol(
                        "directory continuation did not advance".to_owned(),
                    ));
                }
                if entries.len().saturating_add(page.len()) > MAX_DIRECTORY_ENTRIES {
                    return Err(NinePError::DirectoryLimit {
                        limit: MAX_DIRECTORY_ENTRIES,
                    });
                }
                entries.extend(page);
                offset = next;
            }
        })
    }

    /// Summary: submits one complete write message at offset zero and returns only after `Rwrite`.
    /// 在 offset 0 提交一条完整写消息，并在 `Rwrite` 后返回。
    /// Invariants: this confirms Hub acceptance only; no agent result is awaited.
    /// 不变量：仅确认 Hub 已受理；绝不等待 agent 结果。
    pub fn write(&mut self, path: &str, data: &[u8]) -> Result<usize, NinePError> {
        self.with_path_fid(path, |client, fid, _| {
            let count = u32::try_from(data.len())
                .map_err(|_| NinePError::Protocol("write body exceeds u32".to_owned()))?;
            let mut body = Vec::with_capacity(16 + data.len());
            push_u32(&mut body, fid);
            push_u64(&mut body, 0);
            push_u32(&mut body, count);
            body.extend_from_slice(data);
            let response = client.request(T_WRITE, body)?;
            let mut reader = Reader::new(&response);
            let opcode = reader.u8()?;
            let _tag = reader.u16()?;
            if opcode != R_WRITE {
                return Err(NinePError::Protocol("expected Rwrite".to_owned()));
            }
            let accepted = reader.u32()? as usize;
            reader.finish()?;
            if accepted != data.len() {
                return Err(NinePError::Protocol(
                    "Rwrite count differs from the submitted body".to_owned(),
                ));
            }
            Ok(accepted)
        })
    }

    fn negotiate(&mut self) -> Result<(), NinePError> {
        let mut body = Vec::new();
        push_u32(&mut body, MAX_MSIZE);
        push_string(&mut body, PROTOCOL_VERSION)?;
        let response = self.request_with_tag(NO_TAG, T_VERSION, body)?;
        let mut reader = Reader::new(&response);
        let opcode = reader.u8()?;
        let tag = reader.u16()?;
        if opcode != R_VERSION || tag != NO_TAG {
            return Err(NinePError::Protocol("expected Rversion".to_owned()));
        }
        let msize = reader.u32()?;
        let version = reader.string()?;
        reader.finish()?;
        if version != PROTOCOL_VERSION || !(MIN_MSIZE..=MAX_MSIZE).contains(&msize) {
            return Err(NinePError::Protocol(
                "Hub did not accept the required protocol or message size".to_owned(),
            ));
        }
        self.msize = msize;
        Ok(())
    }

    fn attach(&mut self) -> Result<(), NinePError> {
        let mut body = Vec::new();
        push_u32(&mut body, ROOT_FID);
        push_u32(&mut body, NO_FID);
        push_string(&mut body, "root")?;
        push_string(&mut body, "/")?;
        push_u32(&mut body, 0);
        let response = self.request(T_ATTACH, body)?;
        let mut reader = Reader::new(&response);
        let opcode = reader.u8()?;
        let _tag = reader.u16()?;
        if opcode != R_ATTACH {
            return Err(NinePError::Protocol("expected Rattach".to_owned()));
        }
        let _qid = reader.qid()?;
        reader.finish()
    }

    fn with_path_fid<T>(
        &mut self,
        path: &str,
        operation: impl FnOnce(&mut Self, u32, Qid) -> Result<T, NinePError>,
    ) -> Result<T, NinePError> {
        let (fid, qid) = self.open_path(path)?;
        let outcome = operation(self, fid, qid);
        let released = self.clunk(fid);
        match (outcome, released) {
            (Ok(value), Ok(())) => Ok(value),
            (Err(error), _) => Err(error),
            (Ok(_), Err(error)) => Err(error),
        }
    }

    fn open_path(&mut self, path: &str) -> Result<(u32, Qid), NinePError> {
        let canonical = validate_canonical_path(path)
            .map_err(|error| NinePError::Protocol(error.to_string()))?;
        let fid = self.allocate_fid()?;
        let names: Vec<&str> = if canonical == "/" {
            Vec::new()
        } else {
            canonical[1..].split('/').collect()
        };
        let mut body = Vec::new();
        push_u32(&mut body, ROOT_FID);
        push_u32(&mut body, fid);
        push_u16(
            &mut body,
            u16::try_from(names.len())
                .map_err(|_| NinePError::Protocol("too many walk names".to_owned()))?,
        );
        for name in names {
            push_string(&mut body, name)?;
        }
        let response = self.request(T_WALK, body)?;
        let mut reader = Reader::new(&response);
        let opcode = reader.u8()?;
        let _tag = reader.u16()?;
        if opcode != R_WALK {
            return Err(NinePError::Protocol("expected Rwalk".to_owned()));
        }
        let count = reader.u16()? as usize;
        let expected = if canonical == "/" {
            0
        } else {
            canonical[1..].split('/').count()
        };
        if count != expected {
            return Err(NinePError::PathNotFound);
        }
        let mut qid = Qid::new(0, QidType::File, 0);
        for _ in 0..count {
            qid = reader.qid()?;
        }
        reader.finish()?;
        Ok((fid, qid))
    }

    fn read_chunk(&mut self, fid: u32, offset: u64, count: usize) -> Result<Vec<u8>, NinePError> {
        let count = u32::try_from(count)
            .map_err(|_| NinePError::Protocol("read count exceeds u32".to_owned()))?;
        let mut body = Vec::new();
        push_u32(&mut body, fid);
        push_u64(&mut body, offset);
        push_u32(&mut body, count);
        let response = self.request(T_READ, body)?;
        let mut reader = Reader::new(&response);
        let opcode = reader.u8()?;
        let _tag = reader.u16()?;
        if opcode != R_READ {
            return Err(NinePError::Protocol("expected Rread".to_owned()));
        }
        let length = reader.u32()? as usize;
        if length > count as usize {
            return Err(NinePError::Protocol(
                "Rread returned more bytes than requested".to_owned(),
            ));
        }
        let data = reader.take(length)?.to_vec();
        reader.finish()?;
        Ok(data)
    }

    fn clunk(&mut self, fid: u32) -> Result<(), NinePError> {
        let mut body = Vec::new();
        push_u32(&mut body, fid);
        let response = self.request(T_CLUNK, body)?;
        let mut reader = Reader::new(&response);
        let opcode = reader.u8()?;
        let _tag = reader.u16()?;
        reader.finish()?;
        if opcode == R_CLUNK {
            Ok(())
        } else {
            Err(NinePError::Protocol("expected Rclunk".to_owned()))
        }
    }

    fn allocate_fid(&mut self) -> Result<u32, NinePError> {
        let fid = self.next_fid;
        self.next_fid = self
            .next_fid
            .checked_add(1)
            .ok_or_else(|| NinePError::Protocol("fid space exhausted".to_owned()))?;
        Ok(fid)
    }

    fn request(&mut self, opcode: u8, body: Vec<u8>) -> Result<Vec<u8>, NinePError> {
        let tag = self.next_tag;
        self.next_tag = self
            .next_tag
            .checked_add(1)
            .ok_or_else(|| NinePError::Protocol("tag space exhausted".to_owned()))?;
        self.request_with_tag(tag, opcode, body)
    }

    fn request_with_tag(
        &mut self,
        tag: u16,
        opcode: u8,
        body: Vec<u8>,
    ) -> Result<Vec<u8>, NinePError> {
        let size = body
            .len()
            .checked_add(7)
            .and_then(|value| u32::try_from(value).ok())
            .ok_or_else(|| NinePError::Protocol("request frame exceeds u32".to_owned()))?;
        if size > self.msize {
            return Err(NinePError::Protocol(
                "request exceeds negotiated msize".to_owned(),
            ));
        }
        let mut frame = Vec::with_capacity(size as usize);
        push_u32(&mut frame, size);
        frame.push(opcode);
        push_u16(&mut frame, tag);
        frame.extend_from_slice(&body);
        self.stream.write_all(&frame)?;
        self.stream.flush()?;
        self.read_response(tag)
    }

    fn read_response(&mut self, expected_tag: u16) -> Result<Vec<u8>, NinePError> {
        let mut prefix = [0_u8; 4];
        self.stream.read_exact(&mut prefix)?;
        let size = u32::from_le_bytes(prefix);
        if !(7..=self.msize).contains(&size) {
            return Err(NinePError::Protocol(
                "invalid response frame size".to_owned(),
            ));
        }
        let mut response = vec![0_u8; size as usize - 4];
        self.stream.read_exact(&mut response)?;
        let mut reader = Reader::new(&response);
        let opcode = reader.u8()?;
        let tag = reader.u16()?;
        if tag != expected_tag {
            return Err(NinePError::Protocol("response tag mismatch".to_owned()));
        }
        if opcode == R_ERROR {
            let errno = reader.u32()?;
            reader.finish()?;
            return Err(NinePError::Server(errno));
        }
        Ok(response)
    }
}

fn read_bounded(
    limit: usize,
    mut read_chunk: impl FnMut(u64, usize) -> Result<Vec<u8>, NinePError>,
) -> Result<Vec<u8>, NinePError> {
    let mut output = Vec::new();
    let mut offset = 0_u64;
    loop {
        let remaining = limit
            .checked_sub(output.len())
            .ok_or(NinePError::ReadLimit { limit })?;
        let is_full = remaining == 0;
        let requested = if is_full {
            1
        } else {
            remaining.min(READ_CHUNK_SIZE)
        };
        let chunk = read_chunk(offset, requested)?;
        if chunk.is_empty() {
            return Ok(output);
        }
        if is_full {
            return Err(NinePError::ReadLimit { limit });
        }
        offset = offset
            .checked_add(chunk.len() as u64)
            .ok_or_else(|| NinePError::Protocol("read offset overflow".to_owned()))?;
        output.extend_from_slice(&chunk);
    }
}

fn connect_tcp(address: &str, timeout: Duration) -> Result<TcpStream, NinePError> {
    let started = Instant::now();
    let addresses = resolve_tcp_addresses(address, remaining_tcp_time(started, timeout)?)?;
    let mut last_error = None;
    for address in addresses {
        let remaining = remaining_tcp_time(started, timeout)?;
        match TcpStream::connect_timeout(&address, remaining) {
            Ok(stream) => return Ok(stream),
            Err(error) => last_error = Some(error),
        }
    }
    match last_error {
        Some(error) => Err(NinePError::Transport(error)),
        None => Err(NinePError::Configuration(
            "Hub address resolved to no socket addresses".to_owned(),
        )),
    }
}

// WARN: a timed-out resolver thread is detached because standard DNS resolution cannot be cancelled; callers must use a finite timeout and avoid retry storms. 标准 DNS 解析无法取消，超时解析线程会分离；调用方必须使用有限超时并避免重试风暴。
fn resolve_tcp_addresses(address: &str, timeout: Duration) -> Result<Vec<SocketAddr>, NinePError> {
    if let Ok(address) = address.parse::<SocketAddr>() {
        return Ok(vec![address]);
    }
    let address = address.to_owned();
    let (sender, receiver) = mpsc::sync_channel(1);
    thread::Builder::new()
        .name("fouettes-9p-resolve".to_owned())
        .spawn(move || {
            let resolved = address
                .to_socket_addrs()
                .map(|addresses| addresses.collect::<Vec<_>>());
            let _ = sender.send(resolved);
        })?;
    match receiver.recv_timeout(timeout) {
        Ok(Ok(addresses)) => Ok(addresses),
        Ok(Err(error)) => Err(NinePError::Transport(error)),
        Err(mpsc::RecvTimeoutError::Timeout) => Err(tcp_timeout()),
        Err(mpsc::RecvTimeoutError::Disconnected) => Err(NinePError::Configuration(
            "DNS resolver exited without a result".to_owned(),
        )),
    }
}

fn remaining_tcp_time(started: Instant, timeout: Duration) -> Result<Duration, NinePError> {
    timeout
        .checked_sub(started.elapsed())
        .filter(|remaining| !remaining.is_zero())
        .ok_or_else(tcp_timeout)
}

fn tcp_timeout() -> NinePError {
    NinePError::Transport(std::io::Error::new(
        std::io::ErrorKind::TimedOut,
        "TCP connection deadline elapsed",
    ))
}

fn parse_getattr(frame: &[u8]) -> Result<Stat, NinePError> {
    let mut reader = Reader::new(frame);
    let opcode = reader.u8()?;
    let _tag = reader.u16()?;
    if opcode != R_GETATTR {
        return Err(NinePError::Protocol("expected Rgetattr".to_owned()));
    }
    let _valid = reader.u64()?;
    let qid = reader.qid()?;
    let mode = reader.u32()?;
    let _uid = reader.u32()?;
    let _gid = reader.u32()?;
    let _nlink = reader.u64()?;
    let _rdev = reader.u64()?;
    let size = reader.u64()?;
    let _block_size = reader.u64()?;
    let _blocks = reader.u64()?;
    let _timestamps_and_versions = reader.take(80)?;
    reader.finish()?;
    Ok(Stat { qid, mode, size })
}

fn parse_directory(data: &[u8]) -> Result<Vec<DirectoryEntry>, NinePError> {
    let mut reader = Reader::new(data);
    let mut entries = Vec::new();
    while !reader.is_empty() {
        let qid = reader.qid()?;
        let offset = reader.u64()?;
        let entry_type = reader.u8()?;
        let name = reader.string()?;
        if name.is_empty() || name == "." || name == ".." || name.contains('/') {
            return Err(NinePError::Protocol(
                "invalid directory entry name".to_owned(),
            ));
        }
        entries.push(DirectoryEntry {
            name,
            qid,
            offset,
            entry_type,
        });
    }
    Ok(entries)
}

struct Reader<'a> {
    input: &'a [u8],
    position: usize,
}

impl<'a> Reader<'a> {
    fn new(input: &'a [u8]) -> Self {
        Self { input, position: 0 }
    }

    fn is_empty(&self) -> bool {
        self.position == self.input.len()
    }

    fn take(&mut self, length: usize) -> Result<&'a [u8], NinePError> {
        let end = self
            .position
            .checked_add(length)
            .ok_or_else(|| NinePError::Protocol("response length overflow".to_owned()))?;
        let value = self
            .input
            .get(self.position..end)
            .ok_or_else(|| NinePError::Protocol("truncated response".to_owned()))?;
        self.position = end;
        Ok(value)
    }

    fn u8(&mut self) -> Result<u8, NinePError> {
        Ok(self.take(1)?[0])
    }

    fn u16(&mut self) -> Result<u16, NinePError> {
        let bytes: [u8; 2] = self
            .take(2)?
            .try_into()
            .map_err(|_| NinePError::Protocol("invalid u16 field".to_owned()))?;
        Ok(u16::from_le_bytes(bytes))
    }

    fn u32(&mut self) -> Result<u32, NinePError> {
        let bytes: [u8; 4] = self
            .take(4)?
            .try_into()
            .map_err(|_| NinePError::Protocol("invalid u32 field".to_owned()))?;
        Ok(u32::from_le_bytes(bytes))
    }

    fn u64(&mut self) -> Result<u64, NinePError> {
        let bytes: [u8; 8] = self
            .take(8)?
            .try_into()
            .map_err(|_| NinePError::Protocol("invalid u64 field".to_owned()))?;
        Ok(u64::from_le_bytes(bytes))
    }

    fn string(&mut self) -> Result<String, NinePError> {
        let length = self.u16()? as usize;
        let bytes = self.take(length)?;
        String::from_utf8(bytes.to_vec())
            .map_err(|_| NinePError::Protocol("response string is not UTF-8".to_owned()))
    }

    fn qid(&mut self) -> Result<Qid, NinePError> {
        let qid_type = match self.u8()? {
            0 => QidType::File,
            0x80 => QidType::Directory,
            _ => return Err(NinePError::Protocol("unknown QID type".to_owned())),
        };
        let version = self.u32()?;
        let path = self.u64()?;
        Ok(Qid::new(path, qid_type, version))
    }

    fn finish(&self) -> Result<(), NinePError> {
        if self.is_empty() {
            Ok(())
        } else {
            Err(NinePError::Protocol("trailing response bytes".to_owned()))
        }
    }
}

fn push_u16(output: &mut Vec<u8>, value: u16) {
    output.extend_from_slice(&value.to_le_bytes());
}

fn push_u32(output: &mut Vec<u8>, value: u32) {
    output.extend_from_slice(&value.to_le_bytes());
}

fn push_u64(output: &mut Vec<u8>, value: u64) {
    output.extend_from_slice(&value.to_le_bytes());
}

fn push_string(output: &mut Vec<u8>, value: &str) -> Result<(), NinePError> {
    let length = u16::try_from(value.len())
        .map_err(|_| NinePError::Protocol("protocol string exceeds u16".to_owned()))?;
    push_u16(output, length);
    output.extend_from_slice(value.as_bytes());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read_source(source: &[u8], offset: u64, count: usize) -> Result<Vec<u8>, NinePError> {
        let start = usize::try_from(offset)
            .map_err(|_| NinePError::Protocol("test offset overflow".to_owned()))?;
        if start >= source.len() {
            return Ok(Vec::new());
        }
        let end = start.saturating_add(count).min(source.len());
        Ok(source[start..end].to_vec())
    }

    #[test]
    fn read_bounded_when_file_is_exactly_at_limit_reads_eof_and_succeeds() {
        let source = b"1234";
        let output = read_bounded(source.len(), |offset, count| {
            read_source(source, offset, count)
        })
        .expect("exact-limit file");
        assert_eq!(output, source);
    }

    #[test]
    fn read_bounded_when_file_exceeds_limit_rejects_extra_byte() {
        let source = b"12345";
        let result = read_bounded(4, |offset, count| read_source(source, offset, count));
        assert!(matches!(result, Err(NinePError::ReadLimit { limit: 4 })));
    }

    #[test]
    fn connect_tcp_when_listener_is_available_honors_bounded_connect_path() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind test listener");
        let address = listener.local_addr().expect("listener address").to_string();
        let stream = connect_tcp(&address, Duration::from_millis(100)).expect("connect in time");
        drop(stream);
    }

    #[test]
    fn directory_when_entries_are_complete_decodes_all_fields() {
        let mut data = vec![0x80, 2, 0, 0, 0];
        data.extend_from_slice(&7_u64.to_le_bytes());
        data.extend_from_slice(&9_u64.to_le_bytes());
        data.push(4);
        push_string(&mut data, "ctl").expect("encode name");
        let entries = parse_directory(&data).expect("decode directory");
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].name, "ctl");
        assert_eq!(entries[0].qid, Qid::new(7, QidType::Directory, 2));
        assert_eq!(entries[0].offset, 9);
        assert_eq!(entries[0].entry_type, 4);
    }

    #[test]
    fn directory_when_name_is_unsafe_rejects_entry() {
        let mut data = vec![0, 0, 0, 0, 0];
        data.extend_from_slice(&0_u64.to_le_bytes());
        data.extend_from_slice(&1_u64.to_le_bytes());
        data.push(8);
        push_string(&mut data, "../escape").expect("encode name");
        assert!(parse_directory(&data).is_err());
    }

    #[test]
    fn getattr_when_response_has_reserved_fields_decodes_size() {
        let mut frame = vec![R_GETATTR, 1, 0];
        push_u64(&mut frame, GETATTR_ALL);
        frame.push(0);
        push_u32(&mut frame, 3);
        push_u64(&mut frame, 11);
        push_u32(&mut frame, 0o400);
        push_u32(&mut frame, 0);
        push_u32(&mut frame, 0);
        push_u64(&mut frame, 1);
        push_u64(&mut frame, 0);
        push_u64(&mut frame, 42);
        push_u64(&mut frame, 4096);
        push_u64(&mut frame, 1);
        frame.extend_from_slice(&[0_u8; 80]);
        let stat = parse_getattr(&frame).expect("decode getattr");
        assert_eq!(stat.qid, Qid::new(11, QidType::File, 3));
        assert_eq!(stat.mode, 0o400);
        assert_eq!(stat.size, 42);
    }
}
