// SPDX-License-Identifier: GPL-3.0-only
//! 免 VPN 回环验证：走 lockdownd 的 AF_UNIX socket（/var/run/lockdown.sock）。
//!
//! 为什么不是 62078：
//!   App 容器沙盒里有 `(deny network-outbound (remote tcp "localhost:62078"))`
//!   （Apple 在 WebKit 的 iOS profile 里公开过同一行，rdar://9876970），
//!   所以 App 连 127.0.0.1 / ::1 / fe80::1%lo0 / en0 自己的地址全部 EPERM。
//!   lockdownd 同时还从 launchd 激活了一个 0777 的 unix socket，它的 accept
//!   路径对 AF_UNIX 不做 IP / utun / wireless 检查（type=4 直接放行），
//!   原本是给 usbmuxd 转发 USB lockdown 用的。
//!
//! 三个入口（都阻塞，Swift 侧要放后台线程）：
//!   gx_unix_diag()        —— 只读探测：connect + QueryType + GetValue + StartService
//!   gx_unix_pair()        —— 设备本地做一次经典 Pair（弹「信任此电脑？」）
//!   gx_unix_coredevice()  —— 用配对文件开 CoreDeviceProxy（CDTunnel 握手）

use std::fmt::Write as _;
use std::future::Future;
use std::pin::Pin;
use std::time::Duration;

use idevice::pairing_file::PairingFile;
use idevice::provider::IdeviceProvider;
use idevice::services::core_device_proxy::CoreDeviceProxy;
use idevice::services::lockdown::LockdownClient;
use idevice::{Idevice, IdeviceError, IdeviceService};
use tokio::net::{TcpStream, UnixStream};
use tokio::time::timeout;

use super::run_with_large_stack;

const LOCKDOWN_SOCK: &str = "/var/run/lockdown.sock";
const CORE_DEVICE_PROXY: &str = "com.apple.internal.devicecompute.CoreDeviceProxy";

// ---------------------------------------------------------------------------
// Provider：62078 → AF_UNIX；服务端口 → ::1 / 127.0.0.1 依次回退
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct UnixProvider {
    pairing_file: PairingFile,
    label: String,
}

impl IdeviceProvider for UnixProvider {
    fn connect(
        &self,
        port: u16,
    ) -> Pin<Box<dyn Future<Output = Result<Idevice, IdeviceError>> + Send>> {
        let label = self.label.clone();
        Box::pin(async move {
            if port == 62078 {
                let stream = UnixStream::connect(LOCKDOWN_SOCK).await?;
                return Ok(Idevice::new(Box::new(stream), label));
            }
            // lockdownd 给「没有 HostIP 的客户端」建服务监听时会选 AF_INET6，
            // 所以先试 ::1，再试 127.0.0.1。
            let mut last: Option<std::io::Error> = None;
            for host in ["::1", "127.0.0.1"] {
                match TcpStream::connect((host, port)).await {
                    Ok(stream) => return Ok(Idevice::new(Box::new(stream), label)),
                    Err(e) => last = Some(e),
                }
            }
            Err(last.unwrap().into())
        })
    }

    fn label(&self) -> &str {
        &self.label
    }

    fn get_pairing_file(
        &self,
    ) -> Pin<Box<dyn Future<Output = Result<PairingFile, IdeviceError>> + Send>> {
        let pf = self.pairing_file.clone();
        Box::pin(async move { Ok(pf) })
    }
}

// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------

fn push(out: &mut String, s: impl AsRef<str>) {
    out.push_str(s.as_ref());
    out.push('\n');
}

fn finish(mut out: String, ok: bool) -> String {
    out.push('\n');
    push(&mut out, if ok { "RESULT: PASS" } else { "RESULT: FAIL" });
    out
}

/// HostID 只需要唯一；这里不引入新依赖，用时间 + pid 拼一个 UUID 形状的串。
fn make_uuid() -> String {
    use std::time::{SystemTime, UNIX_EPOCH};
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let pid = std::process::id() as u128;
    let mix = nanos
        .wrapping_mul(6364136223846793005)
        .wrapping_add(pid.wrapping_mul(1442695040888963407));
    let hex = format!("{:032X}", mix);
    format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}

fn errno_of(e: &std::io::Error) -> String {
    match e.raw_os_error() {
        Some(n) => format!("errno={n} ({})", e),
        None => format!("{e}"),
    }
}

// ---------------------------------------------------------------------------
// 1) 只读探测
// ---------------------------------------------------------------------------

pub fn run() -> String {
    match run_with_large_stack("gx_unix_diag", || {
        let rt = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(rt) => rt,
            Err(e) => return format!("ERROR: tokio runtime: {e}"),
        };
        rt.block_on(diag_async())
    }) {
        Ok(s) => s,
        Err(e) => format!("ERROR: {e}"),
    }
}

async fn diag_async() -> String {
    let mut out = String::new();
    push(&mut out, "=== GestaltX unix-loopback diag ===");
    push(&mut out, format!("socket: {LOCKDOWN_SOCK}"));

    push(&mut out, "");
    push(&mut out, "[1] AF_UNIX connect");
    let stream = match timeout(Duration::from_secs(3), UnixStream::connect(LOCKDOWN_SOCK)).await {
        Ok(Ok(s)) => {
            push(&mut out, "    OK");
            s
        }
        Ok(Err(e)) => {
            push(&mut out, format!("    FAIL: {}", errno_of(&e)));
            push(
                &mut out,
                "    → 如果 errno=1 (EPERM)，说明容器 profile 里也 deny 了这条 unix 路径",
            );
            return finish(out, false);
        }
        Err(_) => {
            push(&mut out, "    FAIL: timeout (lockdownd 没在监听？)");
            return finish(out, false);
        }
    };

    let mut dev = Idevice::new(Box::new(stream), "GXDiag");

    push(&mut out, "");
    push(&mut out, "[2] QueryType (com.apple.mobile.battery)");
    match timeout(Duration::from_secs(3), dev.get_type()).await {
        Ok(Ok(t)) => push(&mut out, format!("    OK: {t}")),
        Ok(Err(e)) => push(&mut out, format!("    FAIL: {e:?}")),
        Err(_) => push(&mut out, "    FAIL: timeout"),
    }

    let mut lockdown = LockdownClient::new(dev);

    push(&mut out, "");
    push(&mut out, "[3] GetValue DeviceName");
    match timeout(
        Duration::from_secs(3),
        lockdown.get_value(Some("DeviceName"), None),
    )
    .await
    {
        Ok(Ok(v)) => push(&mut out, format!("    OK: {v:?}")),
        Ok(Err(e)) => push(&mut out, format!("    FAIL: {e:?}")),
        Err(_) => push(&mut out, "    FAIL: timeout"),
    }

    push(&mut out, "");
    push(&mut out, "[4] StartService CoreDeviceProxy (无 session)");
    let mut service_port: Option<u16> = None;
    match timeout(
        Duration::from_secs(5),
        lockdown.start_service(CORE_DEVICE_PROXY),
    )
    .await
    {
        Ok(Ok((port, ssl))) => {
            push(&mut out, format!("    OK: port={port} ssl={ssl}"));
            service_port = Some(port);
        }
        Ok(Err(e)) => {
            push(&mut out, format!("    拒绝: {e:?}"));
            push(
                &mut out,
                "    （返回 SessionRequired / InvalidHostID 也算好消息：协议通了，只差配对）",
            );
        }
        Err(_) => push(&mut out, "    FAIL: timeout"),
    }

    if let Some(port) = service_port {
        push(&mut out, "");
        push(&mut out, format!("[5] 连服务端口 [::1]:{port}"));
        match timeout(Duration::from_secs(2), TcpStream::connect(("::1", port))).await {
            Ok(Ok(_)) => push(&mut out, "    OK: 沙盒放行临时端口（62078 之外的 loopback 可用）"),
            Ok(Err(e)) => push(&mut out, format!("    FAIL: {}", errno_of(&e))),
            Err(_) => push(&mut out, "    FAIL: timeout"),
        }
    }

    finish(out, true)
}

// ---------------------------------------------------------------------------
// 2) 设备本地配对
// ---------------------------------------------------------------------------

pub fn pair(host_name: &str, out_path: &str) -> String {
    let host_name = host_name.to_string();
    let out_path = out_path.to_string();
    match run_with_large_stack("gx_unix_pair", move || {
        let rt = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(rt) => rt,
            Err(e) => return format!("ERROR: tokio runtime: {e}"),
        };
        rt.block_on(pair_async(&host_name, &out_path))
    }) {
        Ok(s) => s,
        Err(e) => format!("ERROR: {e}"),
    }
}

async fn pair_async(host_name: &str, out_path: &str) -> String {
    let mut out = String::new();
    push(&mut out, "=== GestaltX unix-loopback pairing ===");
    push(&mut out, format!("socket: {LOCKDOWN_SOCK}"));

    let stream = match timeout(Duration::from_secs(3), UnixStream::connect(LOCKDOWN_SOCK)).await {
        Ok(Ok(s)) => s,
        Ok(Err(e)) => {
            push(&mut out, format!("connect FAIL: {}", errno_of(&e)));
            return finish(out, false);
        }
        Err(_) => {
            push(&mut out, "connect FAIL: timeout");
            return finish(out, false);
        }
    };

    let mut lockdown = LockdownClient::new(Idevice::new(Box::new(stream), "GXPair"));
    let host_id = make_uuid();
    let system_buid = make_uuid();
    push(&mut out, format!("HostID: {host_id}"));
    push(&mut out, "    → 设备上应弹出「信任此电脑？」/「要信任此电脑吗？」");
    push(&mut out, "    → 必须在设备解锁状态下点「信任」");

    let pf = match timeout(
        Duration::from_secs(120),
        lockdown.pair(host_id.clone(), system_buid, Some(host_name)),
    )
    .await
    {
        Ok(Ok(pf)) => {
            push(&mut out, "Pair: OK");
            pf
        }
        Ok(Err(e)) => {
            push(&mut out, format!("Pair FAIL: {e:?}"));
            return finish(out, false);
        }
        Err(_) => {
            push(&mut out, "Pair FAIL: timeout（没点信任？）");
            return finish(out, false);
        }
    };

    // serialize() 会消费 PairingFile，所以先写盘再读回来做校验。
    match pf.serialize() {
        Ok(bytes) => match std::fs::write(out_path, &bytes) {
            Ok(()) => push(&mut out, format!("写入: {out_path} ({} bytes)", bytes.len())),
            Err(e) => {
                push(&mut out, format!("写文件 FAIL: {e}"));
                return finish(out, false);
            }
        },
        Err(e) => {
            push(&mut out, format!("serialize FAIL: {e:?}"));
            return finish(out, false);
        }
    }

    match PairingFile::read_from_file(out_path) {
        Ok(p) => {
            push(&mut out, format!("回读 OK: HostID={}", p.host_id));
            push(
                &mut out,
                "下一步：点「③ 打开 CoreDeviceProxy 隧道」验证 RSD 链路",
            );
            finish(out, true)
        }
        Err(e) => {
            push(&mut out, format!("回读 FAIL: {e:?}"));
            finish(out, false)
        }
    }
}

// ---------------------------------------------------------------------------
// 3) CoreDeviceProxy
// ---------------------------------------------------------------------------

pub fn coredevice(pairing_path: &str) -> String {
    let pairing_path = pairing_path.to_string();
    match run_with_large_stack("gx_unix_coredevice", move || {
        let rt = match tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        {
            Ok(rt) => rt,
            Err(e) => return format!("ERROR: tokio runtime: {e}"),
        };
        rt.block_on(coredevice_async(&pairing_path))
    }) {
        Ok(s) => s,
        Err(e) => format!("ERROR: {e}"),
    }
}

async fn coredevice_async(pairing_path: &str) -> String {
    let mut out = String::new();
    push(&mut out, "=== GestaltX CoreDeviceProxy over AF_UNIX ===");
    push(&mut out, format!("pairing: {pairing_path}"));

    let pf = match PairingFile::read_from_file(pairing_path) {
        Ok(p) => p,
        Err(e) => {
            push(&mut out, format!("读配对文件 FAIL: {e:?}"));
            return finish(out, false);
        }
    };

    let provider = UnixProvider {
        pairing_file: pf.clone(),
        label: "GXCoreDevice".to_string(),
    };

    push(&mut out, "");
    push(&mut out, "[1] LockdownClient::connect (unix)");
    let mut lockdown = match timeout(Duration::from_secs(5), LockdownClient::connect(&provider)).await
    {
        Ok(Ok(l)) => {
            push(&mut out, "    OK");
            l
        }
        Ok(Err(e)) => {
            push(&mut out, format!("    FAIL: {e:?}"));
            return finish(out, false);
        }
        Err(_) => {
            push(&mut out, "    FAIL: timeout");
            return finish(out, false);
        }
    };

    push(&mut out, "");
    push(&mut out, "[2] StartSession");
    let legacy = match timeout(Duration::from_secs(10), lockdown.start_session(&pf)).await {
        Ok(Ok(l)) => {
            push(&mut out, format!("    OK: legacy_tls={l}"));
            l
        }
        Ok(Err(e)) => {
            push(&mut out, format!("    FAIL: {e:?}"));
            push(
                &mut out,
                "    → InvalidHostID 说明配对记录没被接受；重新跑一次「② 设备本地配对」",
            );
            return finish(out, false);
        }
        Err(_) => {
            push(&mut out, "    FAIL: timeout");
            return finish(out, false);
        }
    };

    push(&mut out, "");
    push(&mut out, "[3] StartService CoreDeviceProxy");
    let (port, ssl) = match timeout(
        Duration::from_secs(10),
        lockdown.start_service(CORE_DEVICE_PROXY),
    )
    .await
    {
        Ok(Ok(v)) => {
            push(&mut out, format!("    OK: port={} ssl={}", v.0, v.1));
            v
        }
        Ok(Err(e)) => {
            push(&mut out, format!("    FAIL: {e:?}"));
            return finish(out, false);
        }
        Err(_) => {
            push(&mut out, "    FAIL: timeout");
            return finish(out, false);
        }
    };

    push(&mut out, "");
    push(&mut out, format!("[4] 连接服务端口 :{port} (ssl={ssl})"));
    let mut dev = match provider.connect(port).await {
        Ok(d) => {
            push(&mut out, "    OK");
            d
        }
        Err(e) => {
            push(&mut out, format!("    FAIL: {e:?}"));
            return finish(out, false);
        }
    };

    if ssl {
        push(&mut out, "    EnableServiceSSL=true，先做 TLS");
        if let Err(e) = dev.start_session(&pf, legacy).await {
            push(&mut out, format!("    TLS FAIL: {e:?}"));
            return finish(out, false);
        }
    }

    push(&mut out, "");
    push(&mut out, "[5] CDTunnel 握手");
    let proxy = match timeout(Duration::from_secs(10), CoreDeviceProxy::new(dev)).await {
        Ok(Ok(p)) => {
            push(&mut out, "    OK");
            p
        }
        Ok(Err(e)) => {
            push(&mut out, format!("    FAIL: {e:?}"));
            return finish(out, false);
        }
        Err(_) => {
            push(&mut out, "    FAIL: timeout");
            return finish(out, false);
        }
    };

    let info = proxy.tunnel_info();
    push(&mut out, "");
    push(&mut out, "=== 隧道信息 ===");
    let _ = write!(
        out,
        "client_address: {}\nserver_address: {}\nserver_rsd_port: {}\nmtu: {}\n",
        info.client_address, info.server_address, info.server_rsd_port, info.mtu
    );
    push(
        &mut out,
        "→ 到这里就说明「不用 VPN 拿到 RSD」成立；下一步是把 RsdHandshake 接上",
    );
    finish(out, true)
}
