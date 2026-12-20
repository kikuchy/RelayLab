use bytes::Bytes;
use h2::{RecvStream, SendStream, server::SendResponse};
use http::{Method, Request, Response, StatusCode};
use rcgen::PublicKeyData;
use serde_json::{Value, json};
use std::{
    collections::VecDeque,
    future::poll_fn,
    net::{IpAddr, SocketAddr},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering::Relaxed},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use subtle::ConstantTimeEq;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{Semaphore, watch},
    task::JoinSet,
    time::{Instant, timeout},
};
use tokio_rustls::{
    TlsAcceptor,
    rustls::{self, ServerConfig, pki_types::PrivatePkcs8KeyDer},
};

mod bridge;
#[cfg(test)]
mod tests;

const SETUP: Duration = Duration::from_secs(10);
const IDLE: Duration = if cfg!(test) {
    Duration::from_secs(2)
} else {
    Duration::from_secs(45)
};
type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
type Events = Arc<Mutex<VecDeque<Value>>>;

fn log(events: &Events, id: u64, stage: &str, code: &str, up: u64, down: u64) {
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let mut events = events.lock().unwrap();
    if events.len() >= 512 {
        events.pop_front();
    }
    events.push_back(json!({"ms":ms,"connection":id,"stage":stage,"code":code,
        "up":up,"down":down,"target":"selected:8443"}));
}

struct Target {
    authority: String,
    address: SocketAddr,
    token: String,
    slot: Semaphore,
    events: Events,
}

fn valid_host(host: &str) -> bool {
    host.len() <= 253
        && host.is_ascii()
        && host.contains('.')
        && host
            .rsplit('.')
            .next()
            .is_some_and(|s| s.len() >= 2 && s.bytes().all(|c| c.is_ascii_alphabetic()))
        && host.split('.').all(|s| {
            (1..=63).contains(&s.len())
                && !s.starts_with('-')
                && !s.ends_with('-')
                && !s.starts_with("xn--")
                && s.bytes()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
        })
}

impl Target {
    fn new(host: &str, ip: &str, token: &str, events: Events) -> Result<Self> {
        let ip = ip.parse::<IpAddr>()?;
        let lan = match ip {
            IpAddr::V4(a) => a.is_private(),
            IpAddr::V6(a) => a.is_unique_local(),
        };
        // The simulator can run the isolated TCP responder inside the test process.
        let fixture = cfg!(target_abi = "sim")
            && ip == std::net::Ipv4Addr::LOCALHOST
            && host == "probe.invalid";
        if !(lan || fixture)
            || !valid_host(host)
            || token.len() != 64
            || !token.bytes().all(|c| c.is_ascii_hexdigit())
        {
            return Err("invalid configuration".into());
        }
        Ok(Self {
            authority: format!("{host}:8443"),
            address: SocketAddr::new(ip, 8443),
            token: token.into(),
            slot: Semaphore::new(1),
            events,
        })
    }

    fn allows<T>(&self, request: &Request<T>) -> bool {
        let uri = request.uri();
        let mut tokens = request.headers().get_all("x-relaylab-token").iter();
        request.method() == Method::CONNECT
            && uri.scheme().is_none()
            && uri.path_and_query().is_none()
            && uri
                .authority()
                .is_some_and(|a| a.as_str().eq_ignore_ascii_case(&self.authority))
            && request.extensions().get::<h2::ext::Protocol>().is_none()
            && tokens
                .next()
                .is_some_and(|t| bool::from(self.token.as_bytes().ct_eq(t.as_bytes())))
            && tokens.next().is_none()
    }
}

// shortcut: ring lacks post-quantum groups, revisit the provider before distribution.
#[allow(deprecated)]
fn provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

fn identity(raw: bool) -> Result<(TlsAcceptor, Vec<u8>)> {
    let signing_key = rcgen::KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256)?;
    let key = PrivatePkcs8KeyDer::from(signing_key.serialize_der()).into();
    let builder = ServerConfig::builder_with_provider(provider())
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .with_no_client_auth();
    let (mut config, public) = if raw {
        let spki = signing_key.subject_public_key_info();
        let signer = rustls::crypto::ring::sign::any_supported_type(&key)?;
        let certified = rustls::sign::CertifiedKey::new(vec![spki.clone().into()], signer);
        let resolver = rustls::server::AlwaysResolvesServerRawPublicKeys::new(Arc::new(certified));
        (builder.with_cert_resolver(Arc::new(resolver)), spki)
    } else {
        let mut params = rcgen::CertificateParams::new(vec!["127.0.0.1".into()])?;
        let now = time::OffsetDateTime::now_utc();
        params.not_before = now - time::Duration::minutes(5);
        params.not_after = now + time::Duration::days(1);
        params
            .extended_key_usages
            .push(rcgen::ExtendedKeyUsagePurpose::ServerAuth);
        let cert = params.self_signed(&signing_key)?;
        (
            builder.with_single_cert(vec![cert.der().clone()], key)?,
            cert.der().to_vec(),
        )
    };
    config.alpn_protocols = vec![b"h2".to_vec()];
    Ok((TlsAcceptor::from(Arc::new(config)), public))
}

async fn serve(listener: TcpListener, tls: TlsAcceptor, target: Arc<Target>) {
    let mut tasks = JoinSet::new();
    let mut id = 0;
    loop {
        tokio::select! {
            Some(_) = tasks.join_next(), if !tasks.is_empty() => (),
            accepted = listener.accept(), if tasks.len() < 8 => {
                let Ok((tcp,_)) = accepted else {
                    log(&target.events,0,"listener","error",0,0);
                    return;
                };
                id += 1;
                log(&target.events,id,"tcp","accepted",0,0);
                tasks.spawn(session(id, tcp, tls.clone(),target.clone()));
            }
        }
    }
}

async fn session(id: u64, tcp: TcpStream, tls: TlsAcceptor, target: Arc<Target>) {
    let record = |stage, code| log(&target.events, id, stage, code, 0, 0);
    let socket = match timeout(SETUP, tls.accept(tcp)).await {
        Ok(Ok(socket)) => socket,
        Ok(Err(e))
            if matches!(
                e.get_ref()
                    .and_then(|cause| cause.downcast_ref::<rustls::Error>()),
                Some(rustls::Error::NoApplicationProtocol)
            ) =>
        {
            return record("alpn", "error");
        }
        Ok(Err(_)) => return record("tls", "error"),
        Err(_) => return record("tls", "timeout"),
    };
    record("tls", "ok");
    if socket.get_ref().1.alpn_protocol() != Some(b"h2") {
        return record("alpn", "missing");
    }
    record("alpn", "h2");
    let Ok(Ok(mut conn)) = timeout(
        SETUP,
        h2::server::Builder::new()
            .max_concurrent_streams(1)
            .max_header_list_size(8192)
            .handshake(socket),
    )
    .await
    else {
        return record("h2", "error");
    };
    let mut streams = JoinSet::new();
    loop {
        tokio::select! {
            Some(_) = streams.join_next(), if !streams.is_empty() => (),
            _ = tokio::time::sleep(IDLE), if streams.is_empty() => return,
            incoming = conn.accept() => match incoming {
                Some(Ok((req, response))) => { streams.spawn(connect(id,req,response,target.clone())); }
                Some(Err(_)) => return record("h2","closed"),
                None => return,
            }
        }
    }
}

async fn connect(
    id: u64,
    req: Request<RecvStream>,
    mut reply: SendResponse<Bytes>,
    target: Arc<Target>,
) -> Result<()> {
    let reject = |reply: &mut SendResponse<Bytes>, status: StatusCode| {
        log(&target.events, id, "connect", status.as_str(), 0, 0);
        reply.send_response(Response::builder().status(status).body(()).unwrap(), true)
    };
    if !target.allows(&req) {
        reject(&mut reply, StatusCode::FORBIDDEN)?;
        return Ok(());
    }
    let Ok(_slot) = target.slot.try_acquire() else {
        reject(&mut reply, StatusCode::TOO_MANY_REQUESTS)?;
        return Ok(());
    };
    log(&target.events, id, "connect", "authorized", 0, 0);
    let dial = tokio::select! {
        _ = poll_fn(|cx| reply.poll_reset(cx)) => return Ok(()),
        result = timeout(SETUP,TcpStream::connect(target.address)) => result,
    };
    let tcp = match dial {
        Ok(Ok(tcp)) => tcp,
        Ok(Err(_)) => {
            reject(&mut reply, StatusCode::BAD_GATEWAY)?;
            return Ok(());
        }
        Err(_) => {
            reject(&mut reply, StatusCode::GATEWAY_TIMEOUT)?;
            return Ok(());
        }
    };
    let send = reply.send_response(Response::new(()), false)?;
    log(&target.events, id, "connect", "200", 0, 0);
    let mut transfer = Transfer {
        events: target.events.clone(),
        id,
        up: 0.into(),
        down: 0.into(),
        code: "cancelled",
    };
    transfer.code = match forward(tcp, req.into_body(), send, &transfer, IDLE).await {
        Ok(()) => "fin",
        Err(e) if e.is::<tokio::time::error::Elapsed>() => "timeout",
        Err(_) => "reset",
    };
    Ok(())
}

struct Transfer {
    events: Events,
    id: u64,
    up: AtomicU64,
    down: AtomicU64,
    code: &'static str,
}
impl Drop for Transfer {
    fn drop(&mut self) {
        log(
            &self.events,
            self.id,
            "transfer",
            self.code,
            self.up.load(Relaxed),
            self.down.load(Relaxed),
        );
    }
}

async fn forward(
    tcp: impl tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
    mut recv: RecvStream,
    mut send: SendStream<Bytes>,
    stats: &Transfer,
    idle: Duration,
) -> Result<()> {
    let (mut read, mut write) = tokio::io::split(tcp);
    let (tick, mut activity) = watch::channel(Instant::now());
    let upstream = async {
        while let Some(frame) = recv.data().await {
            let data = frame?;
            write.write_all(&data).await?;
            recv.flow_control().release_capacity(data.len())?;
            stats.up.fetch_add(data.len() as u64, Relaxed);
            if !data.is_empty() {
                tick.send_replace(Instant::now());
            }
        }
        write.shutdown().await?;
        Result::Ok(())
    };
    let downstream = async {
        let mut buffer = [0; 16384];
        loop {
            let n = tokio::select! {
                _ = poll_fn(|cx| send.poll_reset(cx)) => return Err("reset".into()),
                n = read.read(&mut buffer) => n?,
            };
            if n == 0 {
                send.send_data(Bytes::new(), true)?;
                return Result::Ok(());
            }
            let mut data = Bytes::copy_from_slice(&buffer[..n]);
            while !data.is_empty() {
                send.reserve_capacity(data.len());
                let available = poll_fn(|cx| send.poll_capacity(cx))
                    .await
                    .ok_or("closed")??;
                let count = data.len().min(available);
                send.send_data(data.split_to(count), false)?;
                stats.down.fetch_add(count as u64, Relaxed);
                tick.send_replace(Instant::now());
            }
        }
    };
    let copy = async { tokio::try_join!(upstream, downstream) };
    tokio::pin!(copy);
    loop {
        let deadline = *activity.borrow_and_update() + idle;
        tokio::select! {
            result = &mut copy => return result.map(|_| ()),
            changed = tokio::time::timeout_at(deadline,activity.changed()) => changed??,
        }
    }
}
