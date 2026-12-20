use super::*;
use rustls::{
    ClientConfig, DigitallySignedStruct, Error, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    pki_types::{CertificateDer, ServerName, UnixTime},
};
use tokio_rustls::TlsConnector;

const HOST: &str = "probe.example";
const AUTH: &str = "probe.example:8443";
const TOKEN: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

#[test]
fn rejects_ambiguous_configuration() {
    for host in [
        "",
        "x",
        "*.example",
        "a..example",
        "-x.example",
        "foo.example.",
        "x:1.example",
        "1.2.3.4",
        "x.org/path",
        "x\0.example",
        "xn--x.example",
    ] {
        assert!(!valid_host(host), "{host}");
    }
    for ip in [
        "127.0.0.1",
        "::1",
        "0.0.0.0",
        "169.254.1.2",
        "8.8.8.8",
        "test.local",
        "10.0.0.1:80",
    ] {
        assert!(Target::new(HOST, ip, TOKEN, Events::default()).is_err());
    }
    let target = Target::new(HOST, "fd00::1", TOKEN, Events::default()).unwrap();
    for name in [
        "sub.probe.example:8443",
        "probe.example:443",
        "probe.example",
        "x@probe.example:8443",
        "https://probe.example:8443/path",
    ] {
        assert!(!target.allows(&request(name, TOKEN)));
    }
    assert!(!target.allows(&request(AUTH, "invalid")));
    assert!(target.allows(&request(AUTH, TOKEN)));
}

fn request(authority: &str, token: &str) -> Request<()> {
    Request::connect(authority)
        .header("x-relaylab-token", token)
        .body(())
        .unwrap()
}

#[derive(Debug)]
struct RawKey(Vec<u8>);

impl ServerCertVerifier for RawKey {
    fn requires_raw_public_keys(&self) -> bool {
        true
    }
    fn verify_server_cert(
        &self,
        cert: &CertificateDer<'_>,
        chain: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> std::result::Result<ServerCertVerified, Error> {
        if cert.as_ref() == self.0 && chain.is_empty() {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(Error::General("wrong key".into()))
        }
    }
    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, Error> {
        Err(Error::General("TLS 1.3 required".into()))
    }
    fn verify_tls13_signature(
        &self,
        msg: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, Error> {
        rustls::crypto::verify_tls13_signature_with_raw_key(
            msg,
            &cert.as_ref().into(),
            dss,
            &provider().signature_verification_algorithms,
        )
    }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![SignatureScheme::ECDSA_NISTP256_SHA256]
    }
}

struct Lab {
    address: SocketAddr,
    origin: TcpListener,
    events: Events,
    tls: TlsConnector,
    server: tokio::task::JoinHandle<()>,
}

impl Lab {
    async fn new(raw: bool) -> Result<Self> {
        Self::with_origin(raw, None).await
    }

    async fn with_origin(raw: bool, port: Option<u16>) -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let origin = TcpListener::bind("127.0.0.1:0").await?;
        let address = listener.local_addr()?;
        let events = Events::default();
        let mut target = Target::new(HOST, "192.168.1.2", TOKEN, events.clone())?;
        target.address = origin.local_addr()?;
        if let Some(port) = port {
            target.address.set_port(port);
        }
        let (tls, public) = identity(raw)?;
        let server = tokio::spawn(serve(listener, tls, Arc::new(target)));
        let builder = ClientConfig::builder_with_provider(provider())
            .with_protocol_versions(&[&rustls::version::TLS13])?;
        let mut config = if raw {
            builder
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(RawKey(public)))
        } else {
            let mut roots = rustls::RootCertStore::empty();
            roots.add(public.into())?;
            builder.with_root_certificates(roots)
        }
        .with_no_client_auth();
        config.alpn_protocols = vec![b"h2".to_vec()];
        Ok(Self {
            address,
            origin,
            events,
            tls: TlsConnector::from(Arc::new(config)),
            server,
        })
    }

    async fn open(&self, req: Request<()>) -> Result<(Response<RecvStream>, SendStream<Bytes>)> {
        let tcp = TcpStream::connect(self.address).await?;
        let socket = self.tls.connect("127.0.0.1".try_into()?, tcp).await?;
        let (mut client, conn) = h2::client::handshake(socket).await?;
        tokio::spawn(conn);
        let (response, send) = client.send_request(req, false)?;
        Ok((response.await?, send))
    }
}

#[tokio::test]
async fn connect_flow_control_half_close_and_redaction() -> Result<()> {
    timeout(SETUP, async {
        for raw in [false, true] {
            let lab = Lab::new(raw).await?;
            assert_eq!(lab.open(request(AUTH, "no")).await?.0.status(), 403);
            assert_eq!(
                lab.open(request("else.example:8443", TOKEN))
                    .await?
                    .0
                    .status(),
                403
            );
            let (res, mut send) = lab.open(request(AUTH, TOKEN)).await?;
            assert_eq!(res.status(), 200);
            assert_eq!(lab.open(request(AUTH, TOKEN)).await?.0.status(), 429);
            let (mut tcp, _) = lab.origin.accept().await?;
            let nonce = format!("trial-{:?}", SystemTime::now());
            let answer = format!("{}-{}", nonce, "x".repeat(200_000));
            let expected = answer.clone();
            let data = nonce.repeat(5000);
            send.send_data(Bytes::copy_from_slice(data.as_bytes()), true)?;
            let origin = tokio::spawn(async move {
                let mut buf = String::new();
                tcp.read_to_string(&mut buf).await?;
                assert_eq!(buf, data);
                tcp.write_all(answer.as_bytes()).await?;
                tcp.shutdown().await
            });
            let mut body = res.into_body();
            let mut result = vec![];
            while let Some(frame) = body.data().await {
                let frame = frame?;
                result.extend_from_slice(&frame);
                body.flow_control().release_capacity(frame.len())?;
            }
            origin.await??;
            assert_eq!(result, expected.as_bytes());
            let events = lab.events.lock().unwrap();
            let logs = json!(*events).to_string();
            assert!(!logs.contains(TOKEN) && !logs.contains(&nonce) && !logs.contains(HOST));
            assert!(events.iter().any(|v| v["code"] == "fin"
                && v["down"] == expected.len()
                && v["up"] == nonce.len() * 5000));
        }
        Result::Ok(())
    })
    .await?
}

#[tokio::test]
async fn reverse_fin_cancel_timeout_and_stop() -> Result<()> {
    timeout(SETUP, async {
        let lab = Lab::new(false).await?;
        let (res, mut send) = lab.open(request(AUTH, TOKEN)).await?;
        let (mut tcp, _) = lab.origin.accept().await?;
        tcp.shutdown().await?;
        let mut body = res.into_body();
        while let Some(frame) = body.data().await {
            assert!(frame?.is_empty());
        }
        send.send_data(Bytes::from_static(b"last"), true)?;
        let mut last = String::new();
        tcp.read_to_string(&mut last).await?;
        assert_eq!(last, "last");
        for action in ["reset", "timeout", "stop"] {
            let (res, mut stream) = lab.open(request(AUTH, TOKEN)).await?;
            assert_eq!(res.status(), 200);
            let (mut tcp, _) = lab.origin.accept().await?;
            match action {
                "reset" => stream.send_reset(h2::Reason::CANCEL),
                "stop" => lab.server.abort(),
                _ => (),
            }
            assert_eq!(tcp.read(&mut [0; 1]).await?, 0);
        }
        assert!(TcpStream::connect(lab.address).await.is_err());
        assert!(
            lab.events
                .lock()
                .unwrap()
                .iter()
                .any(|v| v["code"] == "timeout")
        );
        Result::Ok(())
    })
    .await?
}

#[tokio::test]
async fn rejects_incorrect_tls_name_and_key() -> Result<()> {
    for raw in [false, true] {
        let lab = Lab::new(raw).await?;
        let tls = if raw {
            Lab::new(true).await?.tls
        } else {
            lab.tls.clone()
        };
        let result = tls
            .connect(
                "wrong.example".try_into()?,
                TcpStream::connect(lab.address).await?,
            )
            .await;
        assert!(result.is_err());
    }
    Ok(())
}

#[tokio::test]
#[ignore = "run through tools/test_origin.py with its ephemeral HTTPS service"]
async fn https_origin() -> Result<()> {
    let port = std::env::var("TEST_PORT")?.parse()?;
    let cert = std::fs::read(std::env::var("TEST_CERT")?)?;
    timeout(SETUP, async {
        for raw in [false, true] {
            let trial = std::env::var(if raw { "TRIAL_RPK" } else { "TRIAL" })?;
            let lab = Lab::with_origin(raw, Some(port)).await?;
            let (res, send) = lab.open(request(AUTH, TOKEN)).await?;
            assert_eq!(res.status(), 200);
            let (client, tunnel) = tokio::io::duplex(16384);
            tokio::spawn(async move {
                let stats = Transfer {
                    events: Events::default(),
                    id: 0,
                    up: 0.into(),
                    down: 0.into(),
                    code: "client",
                };
                forward(tunnel, res.into_body(), send, &stats, IDLE).await
            });
            let mut roots = rustls::RootCertStore::empty();
            roots.add(cert.clone().into())?;
            let tls = ClientConfig::builder_with_provider(provider())
                .with_safe_default_protocol_versions()?
                .with_root_certificates(roots)
                .with_no_client_auth();
            let mut inner = TlsConnector::from(Arc::new(tls))
                .connect(HOST.try_into()?, client)
                .await?;
            inner
                .write_all(
                    format!(
                        "GET /probe/{trial} HTTP/1.1\r\nHost: {AUTH}\r\nConnection: close\r\n\r\n"
                    )
                    .as_bytes(),
                )
                .await?;
            let mut answer = String::new();
            inner.read_to_string(&mut answer).await?;
            let (status, body) = answer.split_once("\r\n\r\n").ok_or("bad HTTP")?;
            assert!(status.starts_with("HTTP/1.1 200 "));
            let data: Value = serde_json::from_str(body)?;
            assert_eq!(data["trial"], trial);
            assert_eq!(data["receipt"].as_str().unwrap().len(), 36);
            assert!(
                !json!(*lab.events.lock().unwrap())
                    .to_string()
                    .contains(&trial)
            );
        }
        Result::Ok(())
    })
    .await?
}

#[tokio::test]
async fn records_alpn_mismatch_separately_from_certificate_failure() -> Result<()> {
    let lab = Lab::new(false).await?;
    let mut config = lab.tls.config().as_ref().clone();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    let result = TlsConnector::from(Arc::new(config))
        .connect(
            "127.0.0.1".try_into()?,
            TcpStream::connect(lab.address).await?,
        )
        .await;
    assert!(result.is_err());
    assert!(
        lab.events
            .lock()
            .unwrap()
            .iter()
            .any(|v| v["stage"] == "alpn" && v["code"] == "error")
    );
    Ok(())
}
