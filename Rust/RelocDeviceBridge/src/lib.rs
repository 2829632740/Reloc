use std::{
    collections::HashMap,
    ffi::{CStr, CString, c_char, c_void},
    net::IpAddr,
    os::fd::IntoRawFd,
    sync::{
        Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use base64::{Engine, prelude::BASE64_STANDARD};
use futures_util::FutureExt;
use idevice::{
    IdeviceService as _, RsdService as _,
    dvt::{location_simulation::LocationSimulationClient, remote_server::RemoteServerClient},
    pairing_file::PairingFile,
    provider::{IdeviceProvider as _, TcpProvider},
    remote_pairing::{
        PairableHost, PairableHostInfo, PeerDevice, RemotePairingClient, RpPairingFile,
        RpPairingSocket, connect_tls_psk_tunnel_native,
    },
    services::{
        core_device_proxy::CoreDeviceProxy, lockdown::LockdownClient,
        mobile_image_mounter::ImageMounter, rsd::RsdHandshake,
        simulate_location::LocationSimulationService,
    },
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use serde_json::{Value, json};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream, UnixStream},
    runtime::Runtime,
    sync::{mpsc, oneshot},
};

type EventCallback = extern "C" fn(*const c_char, *mut c_void);

#[derive(Clone, Copy)]
struct Events {
    callback: EventCallback,
    context: usize,
}

impl Events {
    fn send(self, value: Value) {
        if let Ok(text) = CString::new(value.to_string()) {
            (self.callback)(text.as_ptr(), self.context as *mut c_void);
        }
    }
}

enum ParsedPairing {
    Remote(RpPairingFile),
    Lockdown(PairingFile),
}

#[allow(dead_code)]
enum TunnelKeepAlive {
    RemotePairing(RemotePairingClient<RpPairingSocket<TcpStream>>),
    CoreDeviceLockdown,
}

enum SimCommand {
    Set {
        lat: f64,
        lon: f64,
        reply: oneshot::Sender<Result<(), String>>,
    },
    ClearAndClose {
        reply: oneshot::Sender<Result<(), String>>,
    },
}

fn runtime() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_stack_size(4 * 1024 * 1024)
            .enable_all()
            .build()
            .expect("failed to build tokio runtime")
    })
}

fn pairing_sessions() -> &'static Mutex<HashMap<u64, oneshot::Sender<()>>> {
    static SESSIONS: OnceLock<Mutex<HashMap<u64, oneshot::Sender<()>>>> = OnceLock::new();
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn active_tunnels() -> &'static Mutex<HashMap<u64, oneshot::Sender<()>>> {
    static TUNNELS: OnceLock<Mutex<HashMap<u64, oneshot::Sender<()>>>> = OnceLock::new();
    TUNNELS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn active_devsims() -> &'static Mutex<HashMap<u64, mpsc::UnboundedSender<SimCommand>>> {
    static SIMS: OnceLock<Mutex<HashMap<u64, mpsc::UnboundedSender<SimCommand>>>> = OnceLock::new();
    SIMS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn to_c_json(value: Value) -> *mut c_char {
    CString::new(value.to_string())
        .unwrap_or_else(|_| {
            CString::new("{\"ok\":false,\"error\":\"serialization failed\"}").unwrap()
        })
        .into_raw()
}

fn optional_c_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .trim()
        .to_string();
    if s.is_empty() { None } else { Some(s) }
}

fn parse_rp_record(record: *const u8, length: usize) -> Result<RpPairingFile, String> {
    if record.is_null() || length == 0 || length > 2_000_000 {
        return Err("配对数据为空或体积异常".into());
    }
    let bytes = unsafe { std::slice::from_raw_parts(record, length) };
    let parsed = RpPairingFile::from_bytes(bytes).map_err(|_| "配对身份格式无效".to_string())?;
    if parsed.e_private_key.verifying_key() != parsed.e_public_key {
        return Err("配对身份公私钥不匹配".into());
    }
    Ok(parsed)
}

fn parse_any_pairing(record: *const u8, length: usize) -> Result<ParsedPairing, String> {
    if record.is_null() || length == 0 || length > 2_000_000 {
        return Err("配对数据为空或体积异常".into());
    }
    let bytes = unsafe { std::slice::from_raw_parts(record, length) };
    if let Ok(rp) = RpPairingFile::from_bytes(bytes) {
        if rp.e_private_key.verifying_key() != rp.e_public_key {
            return Err("Remote Pairing 配对文件中的 Ed25519 公私钥不匹配".into());
        }
        return Ok(ParsedPairing::Remote(rp));
    }
    if let Ok(ld) = PairingFile::from_bytes(bytes) {
        return Ok(ParsedPairing::Lockdown(ld));
    }
    Err("无法识别的配对文件格式（请使用 iOS 27 本机配对或导入 .rppairing / .mobiledevicepairing / .plist）".into())
}

async fn establish_remote_rsd(
    mut record: RpPairingFile,
    host_ip: IpAddr,
    port: u16,
) -> Result<(TunnelKeepAlive, AdapterHandle, RsdHandshake, u16), String> {
    let stream = TcpStream::connect((host_ip, port)).await.map_err(|e| {
        format!("无法连接回环地址 {host_ip}:{port}（请确认 LocalDevVPN / StosVPN 或代理已开启 10.7.0.1 回环）：{e}")
    })?;
    let _ = stream.set_nodelay(true);

    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), "Reloc");
    client
        .attempt_pair_verify()
        .await
        .map_err(|e| format!("Remote Pairing 身份验证失败：{e}"))?;
    client
        .validate_pairing(&mut record)
        .await
        .map_err(|e| format!("配对记录校验未通过，请重新配对这台设备：{e}"))?;

    let tunnel_port = client
        .create_tcp_listener()
        .await
        .map_err(|e| format!("无法创建设备加密隧道：{e}"))?;
    let key = client.encryption_key().to_vec();

    let tunnel_tcp = TcpStream::connect((host_ip, tunnel_port))
        .await
        .map_err(|e| format!("无法连接设备隧道端口 {tunnel_port}：{e}"))?;
    let _ = tunnel_tcp.set_nodelay(true);
    let cd = connect_tls_psk_tunnel_native(tunnel_tcp, &key)
        .await
        .map_err(|e| format!("TLS-PSK 隧道握手失败：{e}"))?;

    let our_ip: IpAddr = cd
        .info
        .client_address
        .parse()
        .map_err(|_| "隧道本地 IPv6 地址无效".to_string())?;
    let their_ip: IpAddr = cd
        .info
        .server_address
        .parse()
        .map_err(|_| "隧道设备 IPv6 地址无效".to_string())?;
    let rsd_port = cd.info.server_rsd_port;
    let mtu = cd.info.mtu as usize;

    let mut adapter = Adapter::new(Box::new(cd.into_inner()), our_ip, their_ip);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut handle = adapter.to_async_handle();

    let rsd_stream = handle
        .connect(rsd_port)
        .await
        .map_err(|e| format!("无法连接 RSD 服务发现端口 {rsd_port}：{e}"))?;
    let rsd = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSD 服务发现握手失败：{e}"))?;

    Ok((
        TunnelKeepAlive::RemotePairing(client),
        handle,
        rsd,
        rsd_port,
    ))
}

async fn establish_lockdown_rsd(
    pairing_file: PairingFile,
    host_ip: IpAddr,
) -> Result<(TunnelKeepAlive, AdapterHandle, RsdHandshake, u16), String> {
    let provider = TcpProvider {
        addr: host_ip,
        scope_id: None,
        pairing_file,
        label: "Reloc".into(),
    };
    let proxy = CoreDeviceProxy::connect(&provider).await.map_err(|e| {
        format!(
            "无法通过 Lockdown CoreDeviceProxy 建立隧道（请确认 10.7.0.1 回环已开启且开发者模式已打开）：{e}"
        )
    })?;
    let rsd_port = proxy.tunnel_info().server_rsd_port;
    let adapter = proxy
        .create_software_tunnel()
        .map_err(|e| format!("创建 CoreDevice 软件隧道失败：{e}"))?;
    let mut handle = adapter.to_async_handle();
    let rsd_stream = handle
        .connect(rsd_port)
        .await
        .map_err(|e| format!("无法连接 RSD 服务发现端口 {rsd_port}：{e}"))?;
    let rsd = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSD 服务发现握手失败：{e}"))?;
    Ok((TunnelKeepAlive::CoreDeviceLockdown, handle, rsd, rsd_port))
}

async fn establish_any_rsd(
    pairing: &ParsedPairing,
    host_ip: IpAddr,
    port: u16,
) -> Result<(TunnelKeepAlive, AdapterHandle, RsdHandshake, u16), String> {
    match pairing {
        ParsedPairing::Remote(rp) => establish_remote_rsd(rp.clone(), host_ip, port).await,
        ParsedPairing::Lockdown(ld) => establish_lockdown_rsd(ld.clone(), host_ip).await,
    }
}

async fn send_framed_plist<S: AsyncWrite + Unpin>(
    stream: &mut S,
    value: &plist::Value,
) -> Result<(), String> {
    let mut xml = Vec::new();
    plist::to_writer_xml(&mut xml, value).map_err(|e| format!("序列化 plist 失败：{e}"))?;
    let len = (xml.len() as u32).to_be_bytes();
    stream
        .write_all(&len)
        .await
        .map_err(|e| format!("写入 RSDCheckin 长度失败：{e}"))?;
    stream
        .write_all(&xml)
        .await
        .map_err(|e| format!("写入 RSDCheckin 数据失败：{e}"))?;
    stream
        .flush()
        .await
        .map_err(|e| format!("刷新 RSDCheckin 失败：{e}"))?;
    Ok(())
}

async fn recv_framed_plist<S: AsyncRead + Unpin>(
    stream: &mut S,
) -> Result<plist::Dictionary, String> {
    let mut len_buf = [0u8; 4];
    stream
        .read_exact(&mut len_buf)
        .await
        .map_err(|e| format!("读取 RSDCheckin 响应长度失败：{e}"))?;
    let len = u32::from_be_bytes(len_buf) as usize;
    if len == 0 || len > 4 * 1024 * 1024 {
        return Err(format!("RSDCheckin 响应长度异常：{len}"));
    }
    let mut body = vec![0u8; len];
    stream
        .read_exact(&mut body)
        .await
        .map_err(|e| format!("读取 RSDCheckin 响应体失败：{e}"))?;
    plist::from_bytes(&body).map_err(|e| format!("解析 RSDCheckin 响应失败：{e}"))
}

async fn perform_rsd_checkin<S: AsyncRead + AsyncWrite + Unpin>(
    stream: &mut S,
) -> Result<(), String> {
    let mut req = plist::Dictionary::new();
    req.insert("Label".into(), plist::Value::String("Reloc".into()));
    req.insert("ProtocolVersion".into(), plist::Value::String("2".into()));
    req.insert("Request".into(), plist::Value::String("RSDCheckin".into()));
    send_framed_plist(stream, &plist::Value::Dictionary(req)).await?;

    let first = recv_framed_plist(stream).await?;
    if first.get("Request").and_then(|v| v.as_string()) != Some("RSDCheckin") {
        return Err("RSDCheckin 握手回复异常".into());
    }
    let second = recv_framed_plist(stream).await?;
    if second.get("Request").and_then(|v| v.as_string()) != Some("StartService") {
        return Err("RSD StartService 握手回复异常".into());
    }
    Ok(())
}

fn extract_plist_u64(value: &plist::Value) -> Option<u64> {
    match value {
        plist::Value::Integer(int_val) => int_val
            .as_unsigned()
            .or_else(|| int_val.as_signed().and_then(|s| u64::try_from(s).ok())),
        plist::Value::String(s) => {
            let trimmed = s.trim();
            if let Some(hex) = trimmed
                .strip_prefix("0x")
                .or_else(|| trimmed.strip_prefix("0X"))
            {
                u64::from_str_radix(hex, 16).ok()
            } else {
                trimmed.parse::<u64>().ok()
            }
        }
        _ => None,
    }
}

async fn query_ecid_over_rsd(
    handle: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
) -> Result<u64, String> {
    if let Some(val) = rsd.properties.get("UniqueChipID")
        && let Some(ecid) = extract_plist_u64(val)
    {
        return Ok(ecid);
    }
    let mut ld = LockdownClient::connect_rsd(handle, rsd)
        .await
        .map_err(|e| format!("无法连接 RSD lockdownd 读取 ECID：{e}"))?;
    let val = ld
        .get_value(Some("UniqueChipID"), None)
        .await
        .map_err(|e| format!("读取设备 UniqueChipID 失败：{e}"))?;
    extract_plist_u64(&val).ok_or_else(|| "设备 UniqueChipID 格式无效".to_string())
}

async fn pair_on_device(request: Value, events: Events) -> Result<Value, String> {
    let mut record = match request["record"].as_str().filter(|s| !s.is_empty()) {
        Some(text) => {
            let bytes = BASE64_STANDARD
                .decode(text)
                .map_err(|_| "无法读取已保存的配对身份".to_string())?;
            RpPairingFile::from_bytes(&bytes)
                .map_err(|_| "已保存的配对身份无效，请重新导入".to_string())?
        }
        None => {
            let nonce = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_err(|_| "系统时间无效".to_string())?
                .as_nanos();
            RpPairingFile::generate(&format!("Reloc-{nonce}"))
        }
    };

    if record.e_private_key.verifying_key() != record.e_public_key {
        return Err("配对身份的公私钥不匹配".into());
    }
    record.alt_irk = None;

    let mut info = PairableHostInfo::generate("Reloc", "Mac17,7");
    info.identifier = record.identifier().to_string();
    info.udid = record.identifier().to_string();
    if let Some(saved) = request["host_irk"]
        .as_str()
        .and_then(|s| BASE64_STANDARD.decode(s).ok())
        && saved.len() == 16
    {
        info.alt_irk.copy_from_slice(&saved);
    }
    let host_irk = info.alt_irk;

    let listener = TcpListener::bind((std::net::Ipv4Addr::UNSPECIFIED, 0))
        .await
        .map_err(|e| format!("无法启动配对监听：{e}"))?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let txt: HashMap<String, String> = info
        .mdns_txt_records(record.identifier())
        .into_iter()
        .collect();
    events.send(json!({
        "type": "ready",
        "identifier": record.identifier(),
        "port": port,
        "txt": txt,
    }));

    let (stream, _) = listener
        .accept()
        .await
        .map_err(|e| format!("配对连接未建立：{e}"))?;
    events.send(json!({"type": "connected"}));

    let mut host = PairableHost::new(RpPairingSocket::new_device(stream), info);
    let peer = host
        .accept(&mut record, move |pin| async move {
            events.send(json!({"type": "pin", "pin": pin}));
        })
        .await
        .map_err(|e| format!("设备配对未完成：{e}"))?;

    // Keep responder alive briefly while Settings commits the trusted host.
    tokio::time::sleep(Duration::from_millis(800)).await;

    Ok(json!({
        "type": "completed",
        "record": BASE64_STANDARD.encode(record.to_bytes()),
        "host_irk": BASE64_STANDARD.encode(host_irk),
        "udid": peer.remotepairing_udid,
        "device_name": peer.name,
        "device_model": peer.model,
    }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_pairing_validate(record: *const u8, length: usize) -> *mut c_char {
    match parse_any_pairing(record, length) {
        Ok(ParsedPairing::Remote(rp)) => to_c_json(json!({
            "ok": true,
            "kind": "remote_pairing",
            "identifier": rp.identifier(),
        })),
        Ok(ParsedPairing::Lockdown(ld)) => to_c_json(json!({
            "ok": true,
            "kind": "lockdown",
            "identifier": ld.host_id,
            "udid": ld.udid,
        })),
        Err(e) => to_c_json(json!({
            "ok": false,
            "error": e,
        })),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_device_pairing_start(
    request: *const c_char,
    callback: Option<EventCallback>,
    context: *mut c_void,
) -> u64 {
    let Some(callback) = callback else { return 0 };
    if request.is_null() {
        return 0;
    }
    let text = unsafe { CStr::from_ptr(request) }.to_string_lossy();
    if text.len() > 3_000_000 {
        return 0;
    }
    let Ok(request) = serde_json::from_str::<Value>(&text) else {
        return 0;
    };

    static NEXT: AtomicU64 = AtomicU64::new(1);
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let (cancel, cancelled) = oneshot::channel();
    pairing_sessions()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .insert(id, cancel);

    let events = Events {
        callback,
        context: context as usize,
    };

    runtime().spawn(async move {
        let result = tokio::select! {
            _ = cancelled => json!({"type": "cancelled"}),
            value = tokio::time::timeout(
                Duration::from_secs(300),
                std::panic::AssertUnwindSafe(pair_on_device(request, events)).catch_unwind()
            ) => match value {
                Ok(Ok(Ok(value))) => value,
                Ok(Ok(Err(error))) => json!({"type": "failed", "error": error}),
                Ok(Err(_)) => json!({"type": "failed", "error": "配对引擎已结束，请重试"}),
                Err(_) => json!({"type": "failed", "error": "配对等待超时，请返回 Reloc 重试"}),
            }
        };
        pairing_sessions()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(&id);
        events.send(result);
    });

    id
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_device_pairing_cancel(id: u64) {
    if let Some(cancel) = pairing_sessions()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(&id)
    {
        let _ = cancel.send(());
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_device_pairing_matches(
    record: *const u8,
    length: usize,
    identifier: *const c_char,
    tag: *const c_char,
) -> bool {
    if record.is_null() || identifier.is_null() || tag.is_null() || length > 2_000_000 {
        return false;
    }
    let Ok(record) = parse_rp_record(record, length) else {
        return false;
    };
    let Some(irk) = record.alt_irk() else {
        return false;
    };
    let id_str = unsafe { CStr::from_ptr(identifier) }.to_string_lossy();
    let tag_str = unsafe { CStr::from_ptr(tag) }.to_string_lossy();
    PeerDevice::validate_auth_tag(irk, &id_str, &tag_str)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_device_pairing_verify(
    record: *const u8,
    length: usize,
    host_ip: *const c_char,
    port: u16,
) -> *mut c_char {
    if host_ip.is_null() || port == 0 {
        return to_c_json(json!({"ok": false, "error": "设备连接参数无效"}));
    }
    let parsed = match parse_any_pairing(record, length) {
        Ok(r) => r,
        Err(e) => return to_c_json(json!({"ok": false, "error": e})),
    };
    let host: IpAddr = match unsafe { CStr::from_ptr(host_ip) }
        .to_str()
        .ok()
        .and_then(|s| s.parse().ok())
    {
        Some(ip) => ip,
        None => return to_c_json(json!({"ok": false, "error": "回环 IP 地址无效"})),
    };

    let res = runtime().block_on(async move {
        let join = runtime().spawn(async move {
            tokio::time::timeout(Duration::from_secs(16), Box::pin(async move {
                let (_keep_client, mut handle, mut rsd, _rsd_port) =
                    establish_any_rsd(&parsed, host, port).await?;
                let carkit = if rsd.services.contains_key("com.apple.carkit.service.shim.remote") {
                    Some("com.apple.carkit.service.shim.remote".to_string())
                } else if rsd.services.contains_key("com.apple.carkit.service") {
                    Some("com.apple.carkit.service".to_string())
                } else {
                    rsd.services
                        .keys()
                        .find(|k| k.contains("carkit"))
                        .cloned()
                };
                let dtservicehub = rsd.services.contains_key("com.apple.instruments.dtservicehub");

                let mut udid = rsd.uuid.clone();
                if let Ok(mut ld) = LockdownClient::connect_rsd(&mut handle, &mut rsd).await
                    && let Ok(val) = ld.get_value(Some("UniqueDeviceID"), None).await
                    && let Some(s) = val.as_string()
                    && !s.is_empty()
                {
                    udid = s.to_string();
                }

                Ok::<Value, String>(json!({
                    "ok": true,
                    "udid": udid,
                    "carkit_service": carkit,
                    "dtservicehub_mounted": dtservicehub,
                    "services_count": rsd.services.len(),
                }))
            }))
            .await
            .map_err(|_| "设备连接验证超时（请检查 LocalDevVPN / 10.7.0.1 回环是否已开启）".to_string())?
        });
        match join.await {
            Ok(inner) => inner,
            Err(_) => Err("设备连接验证任务异常中止".to_string()),
        }
    });

    match res {
        Ok(v) => to_c_json(v),
        Err(e) => to_c_json(json!({"ok": false, "error": e})),
    }
}

async fn bridge_stream_to_fd<S>(
    keep: Option<TunnelKeepAlive>,
    adapter: Option<AdapterHandle>,
    mut remote_stream: S,
    service_name: String,
    service_port: u16,
) -> Result<Value, String>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (client_unix, mut bridge_unix) =
        UnixStream::pair().map_err(|e| format!("创建本地桥接通道失败：{e}"))?;
    let std_client = client_unix
        .into_std()
        .map_err(|e| format!("转换桥接句柄失败：{e}"))?;
    let raw_fd = std_client.into_raw_fd();

    static NEXT_TUNNEL: AtomicU64 = AtomicU64::new(1);
    let tunnel_id = NEXT_TUNNEL.fetch_add(1, Ordering::Relaxed);
    let (stop_tx, stop_rx) = oneshot::channel::<()>();
    active_tunnels()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .insert(tunnel_id, stop_tx);

    // Keep control socket & software TCP adapter alive for the entire service stream lifetime.
    tokio::spawn(async move {
        let _keep_client = keep;
        let _keep_adapter = adapter;
        tokio::select! {
            _ = stop_rx => {}
            _ = tokio::io::copy_bidirectional(&mut bridge_unix, &mut remote_stream) => {}
        }
        active_tunnels()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(&tunnel_id);
    });

    Ok(json!({
        "ok": true,
        "handle": tunnel_id,
        "fd": raw_fd,
        "service": service_name,
        "port": service_port,
    }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_rppairing_open_service(
    record: *const u8,
    length: usize,
    host_ip: *const c_char,
    port: u16,
    preferred_service: *const c_char,
) -> *mut c_char {
    if host_ip.is_null() || port == 0 {
        return to_c_json(json!({"ok": false, "error": "设备连接参数无效"}));
    }
    let parsed = match parse_any_pairing(record, length) {
        Ok(r) => r,
        Err(e) => return to_c_json(json!({"ok": false, "error": e})),
    };
    let host: IpAddr = match unsafe { CStr::from_ptr(host_ip) }
        .to_str()
        .ok()
        .and_then(|s| s.parse().ok())
    {
        Some(ip) => ip,
        None => return to_c_json(json!({"ok": false, "error": "回环 IP 地址无效"})),
    };
    let preferred = optional_c_str(preferred_service)
        .unwrap_or_else(|| "com.apple.carkit.service".to_string());

    let res = runtime().block_on(async move {
        let join = runtime().spawn(async move {
            tokio::time::timeout(Duration::from_secs(20), Box::pin(async move {
                match establish_any_rsd(&parsed, host, port).await {
                    Ok((keep_client, mut handle, mut rsd, _rsd_port)) => {
                        let candidates = [
                            preferred.as_str(),
                            "com.apple.carkit.service.shim.remote",
                            "com.apple.carkit.service",
                        ];

                        let mut chosen: Option<(String, u16, bool)> = None;
                        for name in candidates {
                            if name.is_empty() {
                                continue;
                            }
                            if let Some(svc) = rsd.services.get(name) {
                                chosen = Some((
                                    name.to_string(),
                                    svc.port,
                                    name.ends_with(".shim.remote"),
                                ));
                                break;
                            }
                        }

                        let (service_name, service_port, needs_checkin) =
                            if let Some(found) = chosen {
                                found
                            } else {
                                let mut ld = LockdownClient::connect_rsd(&mut handle, &mut rsd)
                                    .await
                                    .map_err(|e| format!("无法连接 RSD lockdownd：{e}"))?;
                                let target = if preferred.is_empty() {
                                    "com.apple.carkit.service"
                                } else {
                                    preferred.as_str()
                                };
                                let (svc_port, _ssl) = ld
                                    .start_service(target)
                                    .await
                                    .map_err(|e| format!("无法启动服务 {target}：{e}"))?;
                                (target.to_string(), svc_port, false)
                            };

                        let mut remote_stream = handle
                            .connect(service_port)
                            .await
                            .map_err(|e| {
                                format!("无法连接服务 {service_name} (端口 {service_port})：{e}")
                            })?;

                        if needs_checkin {
                            perform_rsd_checkin(&mut remote_stream).await?;
                        }

                        bridge_stream_to_fd(
                            Some(keep_client),
                            Some(handle),
                            remote_stream,
                            service_name,
                            service_port,
                        )
                        .await
                    }
                    Err(rsd_err) => {
                        // Direct Lockdown StartService fallback (e.g. iOS 16 Lockdown pairing without CoreDeviceProxy).
                        let ParsedPairing::Lockdown(pairing_file) = parsed else {
                            return Err(rsd_err);
                        };
                        let provider = TcpProvider {
                            addr: host,
                            scope_id: None,
                            pairing_file: pairing_file.clone(),
                            label: "Reloc".into(),
                        };
                        let mut ld = LockdownClient::connect(&provider)
                            .await
                            .map_err(|e| format!("无法连接 lockdownd ({host}:62078)：{e}"))?;
                        let legacy = ld
                            .start_session(&pairing_file)
                            .await
                            .map_err(|e| format!("Lockdown 会话握手失败：{e}"))?;
                        let target = if preferred.is_empty() {
                            "com.apple.carkit.service"
                        } else {
                            preferred.as_str()
                        };
                        let (svc_port, ssl) = ld
                            .start_service(target)
                            .await
                            .map_err(|e| format!("无法启动 Lockdown 服务 {target}：{e}"))?;
                        let mut svc_dev = provider
                            .connect(svc_port)
                            .await
                            .map_err(|e| format!("无法连接服务端口 {svc_port}：{e}"))?;
                        if ssl {
                            svc_dev
                                .start_session(&pairing_file, legacy)
                                .await
                                .map_err(|e| format!("服务 TLS 升级失败：{e}"))?;
                        }
                        let raw_socket = svc_dev
                            .get_socket()
                            .ok_or_else(|| "服务连接句柄为空".to_string())?;
                        bridge_stream_to_fd(None, None, raw_socket, target.to_string(), svc_port)
                            .await
                    }
                }
            }))
            .await
            .map_err(|_| "打开设备服务连接超时".to_string())?
        });
        match join.await {
            Ok(inner) => inner,
            Err(_) => Err("打开设备服务任务异常中止".to_string()),
        }
    });

    match res {
        Ok(v) => to_c_json(v),
        Err(e) => to_c_json(json!({"ok": false, "error": e})),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_rppairing_close_service(id: u64) {
    if let Some(stop_tx) = active_tunnels()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(&id)
    {
        let _ = stop_tx.send(());
    }
}

// MARK: - Official Developer Mode LocationSimulation (RSD DVT + Auto DDI Mount + Legacy Lockdown Fallback)

#[derive(Debug)]
enum OpenDevSimFailure {
    DdiRequired,
    Error(String),
}

async fn open_devsim_session(
    parsed: ParsedPairing,
    host: IpAddr,
    port: u16,
    initial_lat: f64,
    initial_lon: f64,
    ddi_paths: Option<(String, String, String)>,
) -> Result<Value, OpenDevSimFailure> {
    match establish_any_rsd(&parsed, host, port).await {
        Ok((mut keep_client, mut handle, mut rsd, mut rsd_port)) => {
            let mut ddi_mounted = false;
            if !rsd.services.contains_key("com.apple.instruments.dtservicehub") {
                let Some((img_path, tc_path, manifest_path)) = ddi_paths else {
                    return Err(OpenDevSimFailure::DdiRequired);
                };

                let image = tokio::fs::read(&img_path)
                    .await
                    .map_err(|e| OpenDevSimFailure::Error(format!("读取 DDI Image.dmg 失败：{e}")))?;
                let trust_cache = tokio::fs::read(&tc_path)
                    .await
                    .map_err(|e| OpenDevSimFailure::Error(format!("读取 DDI trustcache 失败：{e}")))?;
                let build_manifest = tokio::fs::read(&manifest_path)
                    .await
                    .map_err(|e| OpenDevSimFailure::Error(format!("读取 DDI BuildManifest.plist 失败：{e}")))?;

                let ecid = query_ecid_over_rsd(&mut handle, &mut rsd)
                    .await
                    .map_err(OpenDevSimFailure::Error)?;

                let mut mounter = ImageMounter::connect_rsd(&mut handle, &mut rsd)
                    .await
                    .map_err(|e| {
                        OpenDevSimFailure::Error(format!("无法连接设备镜像挂载服务：{e}"))
                    })?;

                if let Err(mount_err) = mounter
                    .mount_personalized_rsd(
                        &mut handle,
                        &mut rsd,
                        image,
                        trust_cache,
                        &build_manifest,
                        None,
                        ecid,
                    )
                    .await
                {
                    let err_str = mount_err.to_string();
                    let lower = err_str.to_lowercase();
                    if !lower.contains("already") && !lower.contains("mounted") {
                        return Err(OpenDevSimFailure::Error(format!(
                            "挂载开发者磁盘镜像（DDI）失败（请确认网络可访问 gs.apple.com 完成个性化签名，且已开启开发者模式）：{err_str}"
                        )));
                    }
                }
                ddi_mounted = true;

                // Allow remoted to register newly mounted /System/Developer services, then refresh RSD.
                tokio::time::sleep(Duration::from_millis(750)).await;
                let refreshed = match handle.connect(rsd_port).await {
                    Ok(s) => RsdHandshake::new(s).await.ok(),
                    Err(_) => None,
                };
                if let Some(new_rsd) = refreshed
                    && new_rsd
                        .services
                        .contains_key("com.apple.instruments.dtservicehub")
                {
                    rsd = new_rsd;
                } else {
                    drop(mounter);
                    drop(handle);
                    drop(keep_client);
                    tokio::time::sleep(Duration::from_millis(450)).await;
                    let (new_keep, new_handle, new_rsd, new_port) =
                        establish_any_rsd(&parsed, host, port)
                            .await
                            .map_err(OpenDevSimFailure::Error)?;
                    keep_client = new_keep;
                    handle = new_handle;
                    rsd = new_rsd;
                    rsd_port = new_port;
                    let _ = rsd_port;
                }

                if !rsd.services.contains_key("com.apple.instruments.dtservicehub") {
                    return Err(OpenDevSimFailure::Error(
                        "已挂载开发者磁盘镜像，但系统尚未开放 dtservicehub 服务，请稍候重试一次".into(),
                    ));
                }
            }

            let dt_port = rsd
                .services
                .get("com.apple.instruments.dtservicehub")
                .map(|s| s.port)
                .ok_or_else(|| {
                    OpenDevSimFailure::Error("未在 RSD 服务表中找到 dtservicehub".into())
                })?;
            let dt_stream = handle.connect(dt_port).await.map_err(|e| {
                OpenDevSimFailure::Error(format!(
                    "无法连接开发者位置模拟服务（dtservicehub:{dt_port}）：{e}"
                ))
            })?;
            let mut remote_server = RemoteServerClient::new(dt_stream);

            let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<SimCommand>();
            let (ready_tx, ready_rx) = oneshot::channel::<Result<(), String>>();

            static NEXT_SIM: AtomicU64 = AtomicU64::new(1);
            let sim_id = NEXT_SIM.fetch_add(1, Ordering::Relaxed);

            tokio::spawn(async move {
                let _keep_client = keep_client;
                let _keep_handle = handle;
                let mut sim = match LocationSimulationClient::new(&mut remote_server).await {
                    Ok(client) => client,
                    Err(e) => {
                        let _ = ready_tx.send(Err(format!("创建 LocationSimulation 通道失败：{e}")));
                        return;
                    }
                };
                if let Err(e) = sim.set(initial_lat, initial_lon).await {
                    let _ = ready_tx.send(Err(format!("下发初始模拟坐标失败：{e}")));
                    return;
                }
                let _ = ready_tx.send(Ok(()));

                while let Some(cmd) = cmd_rx.recv().await {
                    match cmd {
                        SimCommand::Set { lat, lon, reply } => {
                            let res = sim
                                .set(lat, lon)
                                .await
                                .map_err(|e| format!("更新模拟坐标失败：{e}"));
                            let failed = res.is_err();
                            let _ = reply.send(res);
                            if failed {
                                break;
                            }
                        }
                        SimCommand::ClearAndClose { reply } => {
                            let clear_res = match tokio::time::timeout(
                                Duration::from_millis(1200),
                                sim.clear(),
                            )
                            .await
                            {
                                Ok(Ok(())) => Ok(()),
                                Ok(Err(e)) => Err(format!("清理模拟定位失败：{e}")),
                                Err(_) => Err("清理模拟定位超时".into()),
                            };
                            let _ = reply.send(clear_res);
                            break;
                        }
                    }
                }

                active_devsims()
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .remove(&sim_id);
            });

            match ready_rx.await {
                Ok(Ok(())) => {
                    active_devsims()
                        .lock()
                        .unwrap_or_else(|p| p.into_inner())
                        .insert(sim_id, cmd_tx);
                    Ok(json!({
                        "ok": true,
                        "handle": sim_id,
                        "ddi_mounted": ddi_mounted,
                        "service": "com.apple.instruments.server.services.LocationSimulation",
                    }))
                }
                Ok(Err(e)) => Err(OpenDevSimFailure::Error(e)),
                Err(_) => Err(OpenDevSimFailure::Error(
                    "开发者位置模拟服务初始化中断".into(),
                )),
            }
        }
        Err(rsd_err) => {
            // Legacy iOS 16 Lockdown fallback: `com.apple.dt.simulatelocation`.
            let ParsedPairing::Lockdown(pairing_file) = parsed else {
                return Err(OpenDevSimFailure::Error(rsd_err));
            };
            let provider = TcpProvider {
                addr: host,
                scope_id: None,
                pairing_file,
                label: "Reloc".into(),
            };
            let mut legacy_sim = LocationSimulationService::connect(&provider)
                .await
                .map_err(|e| {
                    OpenDevSimFailure::Error(format!(
                        "{rsd_err}；旧版 Lockdown 定位模拟亦不可用：{e}"
                    ))
                })?;

            legacy_sim
                .set(&format!("{initial_lat:.7}"), &format!("{initial_lon:.7}"))
                .await
                .map_err(|e| OpenDevSimFailure::Error(format!("下发初始模拟坐标失败：{e}")))?;

            let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<SimCommand>();
            static NEXT_LEGACY_SIM: AtomicU64 = AtomicU64::new(100_000);
            let sim_id = NEXT_LEGACY_SIM.fetch_add(1, Ordering::Relaxed);

            tokio::spawn(async move {
                while let Some(cmd) = cmd_rx.recv().await {
                    match cmd {
                        SimCommand::Set { lat, lon, reply } => {
                            let res = legacy_sim
                                .set(&format!("{lat:.7}"), &format!("{lon:.7}"))
                                .await
                                .map_err(|e| format!("更新模拟坐标失败：{e}"));
                            let failed = res.is_err();
                            let _ = reply.send(res);
                            if failed {
                                break;
                            }
                        }
                        SimCommand::ClearAndClose { reply } => {
                            let res = tokio::time::timeout(
                                Duration::from_millis(1200),
                                legacy_sim.clear(),
                            )
                            .await
                            .map_err(|_| "清理模拟定位超时".to_string())
                            .and_then(|r| r.map_err(|e| e.to_string()));
                            let _ = reply.send(res);
                            break;
                        }
                    }
                }
                active_devsims()
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .remove(&sim_id);
            });

            active_devsims()
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .insert(sim_id, cmd_tx);

            Ok(json!({
                "ok": true,
                "handle": sim_id,
                "ddi_mounted": false,
                "service": "com.apple.dt.simulatelocation",
            }))
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_devsim_open(
    record: *const u8,
    length: usize,
    host_ip: *const c_char,
    port: u16,
    initial_lat: f64,
    initial_lon: f64,
    ddi_image_path: *const c_char,
    ddi_trustcache_path: *const c_char,
    ddi_manifest_path: *const c_char,
) -> *mut c_char {
    if host_ip.is_null() || port == 0 {
        return to_c_json(json!({"ok": false, "error": "设备连接参数无效"}));
    }
    if !initial_lat.is_finite() || !initial_lon.is_finite() {
        return to_c_json(json!({"ok": false, "error": "模拟经纬度坐标无效"}));
    }
    let parsed = match parse_any_pairing(record, length) {
        Ok(r) => r,
        Err(e) => return to_c_json(json!({"ok": false, "error": e})),
    };
    let host: IpAddr = match unsafe { CStr::from_ptr(host_ip) }
        .to_str()
        .ok()
        .and_then(|s| s.parse().ok())
    {
        Some(ip) => ip,
        None => return to_c_json(json!({"ok": false, "error": "回环 IP 地址无效"})),
    };

    let ddi_paths = match (
        optional_c_str(ddi_image_path),
        optional_c_str(ddi_trustcache_path),
        optional_c_str(ddi_manifest_path),
    ) {
        (Some(img), Some(tc), Some(man)) => Some((img, tc, man)),
        _ => None,
    };

    // Allow up to 75s when mounting DDI + querying Apple TSS; normal open finishes in < 2s.
    let timeout_secs = if ddi_paths.is_some() { 75 } else { 20 };

    let res = runtime().block_on(async move {
        let join = runtime().spawn(async move {
            tokio::time::timeout(
                Duration::from_secs(timeout_secs),
                Box::pin(open_devsim_session(
                    parsed,
                    host,
                    port,
                    initial_lat,
                    initial_lon,
                    ddi_paths,
                )),
            )
            .await
            .map_err(|_| {
                OpenDevSimFailure::Error(
                    "连接开发者位置模拟服务超时（请确认 LocalDevVPN / 10.7.0.1 回环已开启）".into(),
                )
            })?
        });
        match join.await {
            Ok(inner) => inner,
            Err(_) => Err(OpenDevSimFailure::Error(
                "开发者位置模拟服务任务异常中止".into(),
            )),
        }
    });

    match res {
        Ok(v) => to_c_json(v),
        Err(OpenDevSimFailure::DdiRequired) => to_c_json(json!({
            "ok": false,
            "ddi_required": true,
            "error": "需要准备并挂载开发者磁盘镜像（DDI）",
        })),
        Err(OpenDevSimFailure::Error(e)) => to_c_json(json!({
            "ok": false,
            "ddi_required": false,
            "error": e,
        })),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_devsim_set(handle: u64, latitude: f64, longitude: f64) -> *mut c_char {
    if handle == 0 || !latitude.is_finite() || !longitude.is_finite() {
        return to_c_json(json!({"ok": false, "error": "模拟会话或坐标参数无效"}));
    }
    let sender = active_devsims()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .get(&handle)
        .cloned();
    let Some(cmd_tx) = sender else {
        return to_c_json(json!({"ok": false, "error": "开发者位置模拟会话已断开"}));
    };

    let (reply_tx, reply_rx) = oneshot::channel::<Result<(), String>>();
    if cmd_tx
        .send(SimCommand::Set {
            lat: latitude,
            lon: longitude,
            reply: reply_tx,
        })
        .is_err()
    {
        active_devsims()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(&handle);
        return to_c_json(json!({"ok": false, "error": "开发者位置模拟通道已关闭"}));
    }

    let res = runtime().block_on(async move {
        match tokio::time::timeout(Duration::from_secs(5), reply_rx).await {
            Ok(Ok(Ok(()))) => Ok(()),
            Ok(Ok(Err(e))) => Err(e),
            Ok(Err(_)) => Err("开发者位置模拟通道在等待响应时断开".to_string()),
            Err(_) => Err("更新开发者模拟坐标超时".to_string()),
        }
    });

    match res {
        Ok(()) => to_c_json(json!({"ok": true})),
        Err(e) => to_c_json(json!({"ok": false, "error": e})),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_devsim_close(handle: u64) {
    if handle == 0 {
        return;
    }
    let sender = active_devsims()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(&handle);
    let Some(cmd_tx) = sender else {
        return;
    };
    let (reply_tx, reply_rx) = oneshot::channel::<Result<(), String>>();
    if cmd_tx
        .send(SimCommand::ClearAndClose { reply: reply_tx })
        .is_ok()
    {
        let _ = runtime().block_on(async move {
            let _ = tokio::time::timeout(Duration::from_millis(1500), reply_rx).await;
        });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_string_free(value: *mut c_char) {
    if !value.is_null() {
        let _ = unsafe { CString::from_raw(value) };
    }
}
