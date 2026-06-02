use std::sync::Arc;
use std::time::Duration;

use fouettes_agent_core::{echo_responses, ReconnectBackoff};
use fouettes_config::AgentConfig;
use fouettes_proto::{read_frame, write_frame, AgentUplink, Frame, HubDownlink, IntentResponse};
use rustls::pki_types::ServerName;
use rustls::ClientConfig;
use tokio::io::{AsyncWrite, ReadHalf, WriteHalf};
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use tokio::task::JoinHandle;
use tokio::time::{interval, sleep, timeout, MissedTickBehavior};
use tokio_rustls::TlsConnector;
use tracing::{info, warn};

type AgentStream = tokio_rustls::client::TlsStream<TcpStream>;
type AgentWriter = WriteHalf<AgentStream>;
type SharedWriter = Arc<Mutex<AgentWriter>>;

/// Summary: runs the reconnecting uplink until cancelled.
/// 持续运行可重连 uplink 直至取消。
/// Params: TLS configuration and server name are fully validated before the first connection.
/// TLS 配置与服务端名称在首次连接前完成全部校验。
/// Errors: returns only invalid internal timing configuration; network failures trigger reconnect.
/// 仅返回内部定时配置错误；网络失败触发重连。
/// Side effects: performs TCP/TLS IO, sleeps with jitter and emits non-secret structured logs.
/// 副作用：执行 TCP/TLS IO、带抖动休眠并输出不含机密的结构化日志。
pub async fn run(
    config: AgentConfig,
    tls_config: Arc<ClientConfig>,
    server_name: ServerName<'static>,
) -> Result<(), String> {
    let mut backoff = ReconnectBackoff::new(
        duration_ms(config.reconnect_initial)?,
        duration_ms(config.reconnect_max)?,
    )
    .map_err(|error| error.to_string())?;
    loop {
        if let Err(error) = run_connection(
            &config,
            tls_config.clone(),
            server_name.clone(),
            &mut backoff,
        )
        .await
        {
            warn!(event = "agent.connection.closed", error);
        }
        let delay_ms = backoff
            .next_delay_ms(rand::random::<f64>())
            .map_err(|error| error.to_string())?;
        info!(event = "agent.reconnect.wait", delay_ms);
        sleep(Duration::from_millis(delay_ms)).await;
    }
}

async fn run_connection(
    config: &AgentConfig,
    tls_config: Arc<ClientConfig>,
    server_name: ServerName<'static>,
    backoff: &mut ReconnectBackoff,
) -> Result<(), String> {
    let tcp = timeout(
        config.lease_ttl,
        TcpStream::connect(config.hub_addr.as_str()),
    )
    .await
    .map_err(|_| "TCP connect timed out".to_owned())?
    .map_err(|error| format!("TCP connect failed: {error}"))?;
    let connector = TlsConnector::from(tls_config);
    let stream = timeout(config.lease_ttl, connector.connect(server_name, tcp))
        .await
        .map_err(|_| "TLS handshake timed out".to_owned())?
        .map_err(|error| format!("TLS handshake failed: {error}"))?;
    info!(event = "agent.connection.established");
    let (mut reader, writer) = tokio::io::split(stream);
    let writer = Arc::new(Mutex::new(writer));
    {
        let mut locked = writer.lock().await;
        send_message(
            &mut *locked,
            AgentUplink::LeaseRequest {
                ttl_ms: duration_ms(config.lease_ttl)?,
            },
        )
        .await?;
    }
    let renewal = spawn_renewal(
        writer.clone(),
        duration_ms(config.lease_ttl)?,
        config.lease_renew_interval,
    );
    let outcome = receive_messages(&mut reader, &writer, backoff).await;
    renewal.abort();
    let _ = renewal.await;
    outcome
}

// NOTE: frame reads never race the renewal timer; a cancelled read cannot lose a partial prefix or body. 帧读取不与续租定时器竞争；取消读取不会丢失部分前缀或 body。
fn spawn_renewal(writer: SharedWriter, ttl_ms: u64, renew_interval: Duration) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut renew = interval(renew_interval);
        renew.set_missed_tick_behavior(MissedTickBehavior::Delay);
        renew.tick().await;
        loop {
            renew.tick().await;
            let result = {
                let mut locked = writer.lock().await;
                send_message(&mut *locked, AgentUplink::LeaseRequest { ttl_ms }).await
            };
            if let Err(error) = result {
                warn!(event = "agent.lease.renew_failed", error);
                break;
            }
        }
    })
}

async fn receive_messages(
    reader: &mut ReadHalf<AgentStream>,
    writer: &SharedWriter,
    backoff: &mut ReconnectBackoff,
) -> Result<(), String> {
    loop {
        let frame = read_frame(reader)
            .await
            .map_err(|error| error.to_string())?;
        match HubDownlink::decode(frame.body()).map_err(|error| error.to_string())? {
            HubDownlink::LeaseGrant {
                fencing_token,
                expires_at,
            } => {
                backoff.reset();
                info!(event = "agent.lease.granted", fencing_token, expires_at,);
            }
            HubDownlink::Intent(work_order) => {
                info!(
                    event = "agent.intent.received",
                    intent_id = %work_order.intent_id,
                    verb = %work_order.verb,
                    target = %work_order.target,
                    fencing_token = work_order.fencing_token,
                );
                for response in echo_responses(&work_order) {
                    let mut locked = writer.lock().await;
                    send_response(&mut *locked, response).await?;
                }
            }
        }
    }
}

async fn send_response<W>(writer: &mut W, response: IntentResponse) -> Result<(), String>
where
    W: AsyncWrite + Unpin,
{
    let intent_id = match &response {
        IntentResponse::Ack { intent_id }
        | IntentResponse::Result { intent_id, .. }
        | IntentResponse::Uncertain { intent_id, .. } => *intent_id,
    };
    let status = match &response {
        IntentResponse::Ack { .. } => "ack",
        IntentResponse::Result { .. } => "result",
        IntentResponse::Uncertain { .. } => "uncertain",
    };
    send_message(writer, AgentUplink::IntentResponse(response)).await?;
    info!(event = "agent.response.sent", intent_id = %intent_id, status);
    Ok(())
}

async fn send_message<W>(writer: &mut W, message: AgentUplink) -> Result<(), String>
where
    W: AsyncWrite + Unpin,
{
    let encoded = message.encode().map_err(|error| error.to_string())?;
    let frame = Frame::new(encoded).map_err(|error| error.to_string())?;
    write_frame(writer, &frame)
        .await
        .map_err(|error| error.to_string())
}

fn duration_ms(duration: Duration) -> Result<u64, String> {
    u64::try_from(duration.as_millis()).map_err(|_| "duration exceeds u64 milliseconds".to_owned())
}
